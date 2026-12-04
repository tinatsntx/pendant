import Foundation
#if canImport(Security)
import Security
#endif

/// An API key. Its description never shows the key, so printing or interpolating one by mistake
/// reveals nothing (§4.4, §4.5).
public struct APIKey: Sendable, Equatable, CustomStringConvertible, CustomDebugStringConvertible {
    /// The key itself, for the transport's auth header only.
    public let secret: String

    /// Nil for an empty key, or one that is too long or has spaces, line breaks or non-ASCII
    /// characters, which could not go in a header anyway.
    public init?(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.utf8.count <= 512,
              trimmed.unicodeScalars.allSatisfy({ $0.value > 0x20 && $0.value < 0x7f }) else { return nil }
        secret = trimmed
    }

    public var description: String { "APIKey(redacted)" }
    public var debugDescription: String { description }
}

/// When a key can be read. Keys are readable only while the phone is unlocked, unless the owner
/// turned on background cloud use for a feature, which needs the key after the first unlock (§4.4).
public enum KeyAccessibility: String, Sendable, Codable, Equatable {
    case whenUnlockedThisDeviceOnly
    case afterFirstUnlockThisDeviceOnly
}

/// The origin a key was entered for: scheme, host and port, normalized (§4.4).
///
/// The host is lowercased and each non-ASCII label written as IDNA punycode, so "Bücher.example"
/// and "xn--bcher-kva.example" are the same origin. A trailing dot is kept: Foundation sends
/// "printer." as written, and with a DNS search domain "printer" and "printer." can reach different
/// machines, so they are different origins. An IPv6 literal is written in its one canonical form
/// (RFC 5952), so "::1" and "0:0:0:0:0:0:0:1" are the same origin. The port is the scheme's default
/// when the address leaves it out, so an https address with no port and the same address with port
/// 443 are the same origin. A change to any of the three, such as another port or plain http in place
/// of https, is another origin, and a key saved for one is never sent to the other.
public struct KeyOrigin: Sendable, Hashable, CustomStringConvertible {
    public let scheme: String
    public let host: String
    public let port: Int

    public init?(url: URL) {
        guard let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http",
              let rawHost = url.host, let host = Self.normalize(host: rawHost) else { return nil }
        let port = url.port ?? (scheme == "https" ? 443 : 80)
        guard (1...65_535).contains(port) else { return nil }
        self.scheme = scheme
        self.host = host
        self.port = port
    }

    /// Parses the text `description` gives. Anything else, such as a bare host saved by an earlier
    /// build, is no origin at all, so the key it labels is never sent.
    public init?(_ text: String) {
        guard let url = URL(string: text), url.path.isEmpty || url.path == "/", url.query == nil, url.user == nil else { return nil }
        self.init(url: url)
    }

    public var description: String {
        // An IPv6 zone's "%" is written "%25", so the text parses back to this origin.
        "\(scheme)://\(host.contains(":") ? "[\(host.replacingOccurrences(of: "%", with: "%25"))]" : host):\(port)"
    }

    /// `raw` is the host as `URL.host` returns it, which Foundation has already percent-decoded,
    /// the IPv6 zone delimiter ("%25") included. It is not decoded again: a second decoding would turn
    /// the zone of "fe80::1%24", interface index 24, into "$".
    static func normalize(host raw: String) -> String? {
        var host = raw
        if host.hasPrefix("["), host.hasSuffix("]") { host = String(host.dropFirst().dropLast()) }
        host = host.precomposedStringWithCanonicalMapping
        guard !host.isEmpty, !host.contains(where: { $0.isWhitespace || $0 == "/" }) else { return nil }
        // An IPv6 literal is lowercased by its canonical form, and its zone keeps its case: zone
        // names such as interface names can be case-sensitive.
        if host.contains(":") { return canonicalIPv6(host) }
        host = host.lowercased()
        // The trailing dot of a fully qualified name is part of the destination Foundation connects to.
        let trailingDot = host.hasSuffix(".")
        if trailingDot { host.removeLast() }
        guard !host.isEmpty else { return nil }
        var labels: [String] = []
        for label in host.split(separator: ".", omittingEmptySubsequences: false) {
            guard !label.isEmpty else { return nil }
            if label.unicodeScalars.allSatisfy(\.isASCII) {
                labels.append(String(label))
            } else {
                guard let encoded = Punycode.encode(String(label)) else { return nil }
                labels.append("xn--" + encoded)
            }
        }
        return labels.joined(separator: ".") + (trailingDot ? "." : "")
    }

    /// An IPv6 literal in its RFC 5952 form: lowercase hex without leading zeros, the longest run of
    /// two or more zero groups (the first, on a tie) written as "::", and an embedded IPv4 address
    /// written as hex groups. An embedded IPv4 address is accepted only as the last part of the
    /// address (RFC 4291 §2.2), never before "::". A zone ("%en0") is kept as given, case included.
    /// Nil when it is not an IPv6 address.
    static func canonicalIPv6(_ text: String) -> String? {
        var address = Substring(text)
        var zone = ""
        if let percent = text.firstIndex(of: "%") {
            address = text[..<percent]
            zone = String(text[percent...])
            guard zone.count > 1 else { return nil }
        }
        // `endsAddress`: this part ends the address, so its last piece may be an IPv4 address.
        func groups(_ part: Substring, endsAddress: Bool) -> [UInt16]? {
            guard !part.isEmpty else { return [] }
            let pieces = part.split(separator: ":", omittingEmptySubsequences: false)
            var result: [UInt16] = []
            for (index, piece) in pieces.enumerated() {
                if endsAddress, index == pieces.count - 1, piece.contains(".") {
                    let octets = piece.split(separator: ".", omittingEmptySubsequences: false)
                    guard octets.count == 4 else { return nil }
                    var bytes: [UInt16] = []
                    for octet in octets {
                        guard (1...3).contains(octet.count), octet.allSatisfy({ $0.isASCII && $0.isNumber }),
                              let value = UInt16(octet), value <= 255 else { return nil }
                        bytes.append(value)
                    }
                    result += [bytes[0] << 8 | bytes[1], bytes[2] << 8 | bytes[3]]
                } else {
                    guard (1...4).contains(piece.count), piece.allSatisfy(\.isHexDigit), let value = UInt16(piece, radix: 16) else { return nil }
                    result.append(value)
                }
            }
            return result
        }
        let halves = address.components(separatedBy: "::")
        guard halves.count <= 2, let head = groups(Substring(halves[0]), endsAddress: halves.count == 1) else { return nil }
        var all = head
        if halves.count == 2 {
            guard let tail = groups(Substring(halves[1]), endsAddress: true), head.count + tail.count <= 7 else { return nil }
            all += Array(repeating: 0, count: 8 - head.count - tail.count) + tail
        }
        guard all.count == 8 else { return nil }
        // The longest run of at least two zero groups, the first one on a tie.
        var best: Range<Int>?
        var start: Int?
        for index in 0...8 {
            if index < 8, all[index] == 0 {
                if start == nil { start = index }
            } else if let runStart = start {
                if index - runStart >= 2, index - runStart > (best?.count ?? 0) { best = runStart..<index }
                start = nil
            }
        }
        let hex = all.map { String($0, radix: 16) }
        guard let best else { return hex.joined(separator: ":") + zone }
        return hex[..<best.lowerBound].joined(separator: ":") + "::" + hex[best.upperBound...].joined(separator: ":") + zone
    }
}

/// RFC 3492 punycode, for the non-ASCII labels of a host name.
enum Punycode {
    static func encode(_ input: String) -> String? {
        let base = 36, tMin = 1, tMax = 26, skew = 38, damp = 700
        let scalars = input.unicodeScalars.map { Int($0.value) }
        guard scalars.count <= 63 else { return nil }
        var output = ""
        output.unicodeScalars.append(contentsOf: input.unicodeScalars.filter(\.isASCII))
        let basic = output.count
        var handled = basic
        if basic > 0 { output.append("-") }
        var n = 128, delta = 0, bias = 72
        func adapt(_ delta: Int, _ points: Int, _ first: Bool) -> Int {
            var delta = first ? delta / damp : delta / 2
            delta += delta / points
            var k = 0
            while delta > ((base - tMin) * tMax) / 2 {
                delta /= base - tMin
                k += base
            }
            return k + (base - tMin + 1) * delta / (delta + skew)
        }
        func digit(_ value: Int) -> Character {
            Character(Unicode.Scalar(UInt8(value < 26 ? value + 97 : value + 22)))
        }
        while handled < scalars.count {
            guard let next = scalars.filter({ $0 >= n }).min() else { return nil }
            delta += (next - n) * (handled + 1)
            n = next
            for scalar in scalars {
                if scalar < n { delta += 1 }
                guard scalar == n else { continue }
                var q = delta
                var k = base
                while true {
                    let t = k <= bias ? tMin : (k >= bias + tMax ? tMax : k - bias)
                    if q < t { break }
                    output.append(digit(t + (q - t) % (base - t)))
                    q = (q - t) / (base - t)
                    k += base
                }
                output.append(digit(q))
                bias = adapt(delta, handled + 1, handled == basic)
                delta = 0
                handled += 1
            }
            delta += 1
            n += 1
        }
        return output
    }
}

extension ModelCatalog {
    /// Providers the router could use off the phone for a background request, by the router's own
    /// checks (`ModelRouter.eligibility`): the feature allows background use and the provider's
    /// locality, the provider is on the feature's route without an earlier entry closer to the phone,
    /// its model is in this catalog and has a price, and this build has an adapter for it
    /// (`hasAdapter`, false for every network provider in a build without networking). The router
    /// never moves away from the phone along a route, so a cloud entry listed after the on-device
    /// model or after the Mac is never reached, whether or not that earlier entry is usable. Only
    /// these providers' keys need to be readable after the first unlock (§4.4). Keys, spending and
    /// availability can change at any moment, so they are not checked: a provider that may become
    /// usable keeps its key readable. A model with no price never becomes usable until config gives
    /// it one, and then the next reconciliation widens its key.
    public func providersUsedInBackground(policies: [Feature: FeaturePolicy],
                                          hasAdapter: (ProviderSpec) -> Bool = { _ in true }) -> Set<String> {
        // A display-only catalog (the owner's layer unreadable or rejected) never widens a key.
        guard !isDisplayOnly else { return [] }
        var result: Set<String> = []
        for (feature, policy) in policies where policy.allowOffDeviceInBackground {
            var ceiling = Locality.cloud
            for ref in route(for: feature) {
                let spec = provider(ref.provider)
                guard spec?.catalogRevision != ModelCatalog.unusableRevision else { continue }
                guard case .usable(let usable, _) = ModelRouter.eligibility(
                    of: ref, provider: spec, hasAdapter: spec.map(hasAdapter) ?? false, policy: policy, background: true,
                    budget: { budget(for: $0) }, now: nil, ceiling: &ceiling), usable.locality.leavesPhone else { continue }
                result.insert(usable.id)
            }
        }
        return result
    }

    /// When this provider's key should be readable: after the first unlock only while a feature may
    /// use the provider in the background, otherwise only while the iPhone is unlocked.
    public func keyAccessibility(for provider: String, policies: [Feature: FeaturePolicy],
                                 hasAdapter: (ProviderSpec) -> Bool = { _ in true }) -> KeyAccessibility {
        providersUsedInBackground(policies: policies, hasAdapter: hasAdapter).contains(provider)
            ? .afterFirstUnlockThisDeviceOnly : .whenUnlockedThisDeviceOnly
    }
}

extension ModelRegistry {
    /// `ModelCatalog.providersUsedInBackground`, counting only providers this build has an adapter for.
    public func providersUsedInBackground(policies: [Feature: FeaturePolicy]) -> Set<String> {
        catalog.providersUsedInBackground(policies: policies, hasAdapter: { entry($0.id)?.hasAdapter ?? false })
    }

    public func keyAccessibility(for provider: String, policies: [Feature: FeaturePolicy]) -> KeyAccessibility {
        catalog.keyAccessibility(for: provider, policies: policies, hasAdapter: { entry($0.id)?.hasAdapter ?? false })
    }
}

/// What the store knows about a provider's key, without the key.
public enum KeyStatus: Sendable, Equatable {
    case none
    case saved(accessibility: KeyAccessibility)
    /// A key was saved for another origin: another scheme, host or port. It is never sent, and must
    /// be entered again (§4.4).
    case savedForOtherOrigin
    /// A key saved by an earlier version, before origin labels were versioned. Its label cannot be
    /// trusted to name one destination (`KeyLabel`), so it is never sent or widened, and must be
    /// entered again (§4.4).
    case mustBeEnteredAgain
}

/// The text a Keychain item keeps for the origin its key was entered for (§4.4).
///
/// Labels written now are versioned: "v2:" and the origin's `description`. An earlier build reads a
/// versioned label as no origin at all, so it never sends the key.
///
/// A label without a version prefix was written by a build before versioned labels, as the bare
/// origin text, and none of them is trusted. Those builds normalized hosts differently, so one label
/// could stand for more than one destination: they lowercased an IPv6 zone, so "fe80::1%En0" and
/// "fe80::1%en0" got the same label, and they decoded the host a second time, so the zone of
/// "fd00::1%31" (interface index 31) became "1" and its label named "fd00::11", a different
/// address. Rather than reason about which legacy labels are safe, every one is
/// `legacy`: its key is never sent and never widened, its status is `mustBeEnteredAgain`, and AI
/// settings asks the owner to enter it again, which writes a versioned label. A label with another
/// version prefix, written by a later build, is `invalid`.
enum KeyLabel {
    static let prefix = "v2:"

    enum Parsed: Equatable {
        case origin(KeyOrigin)
        /// A label without a version prefix, written before versioned labels: never trusted.
        case legacy
        /// Not an origin this build can read: the key is never sent.
        case invalid
    }

    static func text(for origin: KeyOrigin) -> String { prefix + origin.description }

    static func parse(_ text: String) -> Parsed {
        if text.hasPrefix(prefix) {
            let rest = String(text.dropFirst(prefix.count))
            guard let origin = KeyOrigin(rest), origin.description == rest else { return .invalid }
            return .origin(origin)
        }
        return isVersioned(text) ? .invalid : .legacy
    }

    /// Whether the label starts with a version prefix: "v", digits and ":". A legacy label starts with
    /// its scheme ("http" or "https"), so it never does.
    private static func isVersioned(_ text: String) -> Bool {
        guard text.first == "v", let colon = text.firstIndex(of: ":") else { return false }
        let digits = text[text.index(after: text.startIndex)..<colon]
        return !digits.isEmpty && digits.allSatisfy { $0.isASCII && $0.isNumber }
    }
}

public struct CredentialStoreError: Error, Sendable, Equatable, CustomStringConvertible {
    /// A Keychain status code or a short static reason. Never the key.
    public var description: String
    public init(_ description: String) { self.description = description }
}

/// Where API keys live: the iPhone Keychain in the app, memory in tests and on Linux.
///
/// A key is bound to the origin (scheme, host and port) it was entered for. Reading it for any
/// other origin returns nothing, so a config edit that points a provider at another port, another
/// host or plain http cannot send the key there (§4.4). Keys never appear in config files,
/// UserDefaults, logs, exports or the activity log.
public protocol CredentialStore: Sendable {
    /// Saves or replaces the provider's key. A failure leaves any earlier key as it was.
    func save(_ key: APIKey, provider: String, origin: KeyOrigin, accessibility: KeyAccessibility) throws
    /// The key, only when it was saved for exactly this origin.
    func key(provider: String, origin: KeyOrigin) throws -> APIKey?
    func status(provider: String, origin: KeyOrigin) throws -> KeyStatus
    func remove(provider: String) throws
    /// Changes when the key saved for exactly this origin can be read. Does nothing when no key is
    /// saved for it. A failure leaves the key as it was.
    func changeAccessibility(provider: String, origin: KeyOrigin, to accessibility: KeyAccessibility) throws
    /// Every stored key's provider and class, whatever origin it was saved for, including keys of
    /// providers no longer in config. Never the keys themselves.
    func storedKeys() throws -> [String: KeyAccessibility]
    /// Makes the provider's key readable only while the iPhone is unlocked, whatever origin it was
    /// saved for. Narrowing never sends a key anywhere, so it needs no origin. Does nothing when no
    /// key is stored. A failure leaves the key as it was.
    func restrictToUnlocked(provider: String) throws
}

extension CredentialStore {
    /// Gives every stored key the class it needs now (§4.4). Keys of providers a background-enabled
    /// feature can reach (`ModelCatalog.providersUsedInBackground`) are made readable after the first
    /// unlock, and only when saved for the provider's configured origin. Every other stored key is
    /// narrowed to unlocked-only, including keys of providers removed from config and keys saved for an
    /// origin the provider no longer uses. Each change is in place, so a Keychain failure keeps that
    /// key as it was; the first failure is rethrown after the other keys are done, so reconciliation
    /// never reports success while a key is left in the wrong class.
    ///
    /// It reads only each key's attributes (`status`, `storedKeys`), never the key itself, so it works
    /// while the phone is locked and an unlocked-only key's value cannot be read. When a key's status
    /// cannot be read, that key is left as it was, neither widened nor narrowed, and the failure is
    /// reported.
    public func reconcileAccessibility(catalog: ModelCatalog, policies: [Feature: FeaturePolicy],
                                       hasAdapter: (ProviderSpec) -> Bool = { _ in true }) throws {
        let needed = catalog.providersUsedInBackground(policies: policies, hasAdapter: hasAdapter)
        var firstError: Error?
        func attempt(_ body: () throws -> Void) {
            do { try body() } catch { if firstError == nil { firstError = error } }
        }
        // Providers whose key is not narrowed below: widened, or left alone after a failed read.
        var kept: Set<String> = []
        for spec in catalog.providers where spec.requiresCredential && needed.contains(spec.id) {
            guard let origin = spec.keyOrigin else { continue }
            let current: KeyStatus
            do {
                current = try status(provider: spec.id, origin: origin)
            } catch {
                if firstError == nil { firstError = error }
                kept.insert(spec.id)
                continue
            }
            guard case .saved = current else { continue }
            attempt { try changeAccessibility(provider: spec.id, origin: origin, to: .afterFirstUnlockThisDeviceOnly) }
            kept.insert(spec.id)
        }
        let stored: [String: KeyAccessibility]
        do {
            stored = try storedKeys()
        } catch {
            throw firstError ?? error
        }
        for (provider, accessibility) in stored where accessibility != .whenUnlockedThisDeviceOnly && !kept.contains(provider) {
            attempt { try restrictToUnlocked(provider: provider) }
        }
        if let firstError { throw firstError }
    }

    /// `reconcileAccessibility` for a registry: providers this build has no adapter for are never widened.
    public func reconcileAccessibility(registry: ModelRegistry, policies: [Feature: FeaturePolicy]) throws {
        try reconcileAccessibility(catalog: registry.catalog, policies: policies, hasAdapter: { registry.entry($0.id)?.hasAdapter ?? false })
    }

    /// Providers whose key matches their configured origin, for `RoutingState.savedCredentials`.
    public func providersWithKeys(_ providers: [ProviderSpec]) -> Set<String> {
        Set(providers.compactMap { spec in
            guard spec.requiresCredential, let origin = spec.keyOrigin,
                  case .saved = (try? status(provider: spec.id, origin: origin)) ?? .none else { return nil }
            return spec.id
        })
    }
}

/// Keys in memory, for tests and Linux.
public final class InMemoryCredentialStore: CredentialStore, @unchecked Sendable {
    private struct Entry { var key: APIKey; var origin: KeyOrigin; var accessibility: KeyAccessibility }
    private let lock = NSLock()
    private var entries: [String: Entry] = [:]

    public init() {}

    public func save(_ key: APIKey, provider: String, origin: KeyOrigin, accessibility: KeyAccessibility) throws {
        locked { entries[provider] = Entry(key: key, origin: origin, accessibility: accessibility) }
    }

    public func key(provider: String, origin: KeyOrigin) throws -> APIKey? {
        locked { entries[provider].flatMap { $0.origin == origin ? $0.key : nil } }
    }

    public func status(provider: String, origin: KeyOrigin) throws -> KeyStatus {
        locked {
            guard let entry = entries[provider] else { return .none }
            return entry.origin == origin ? .saved(accessibility: entry.accessibility) : .savedForOtherOrigin
        }
    }

    public func remove(provider: String) throws { locked { entries[provider] = nil } }

    public func storedKeys() throws -> [String: KeyAccessibility] { locked { entries.mapValues(\.accessibility) } }

    public func restrictToUnlocked(provider: String) throws {
        locked { entries[provider]?.accessibility = .whenUnlockedThisDeviceOnly }
    }

    public func changeAccessibility(provider: String, origin: KeyOrigin, to accessibility: KeyAccessibility) throws {
        locked {
            guard entries[provider]?.origin == origin else { return }
            entries[provider]?.accessibility = accessibility
        }
    }

    private func locked<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }
}

#if canImport(Security)
/// The four Keychain calls the store makes. The app uses the system's; tests pass a fake to check
/// that a failed update never loses the key.
public struct KeychainOperations: Sendable {
    public var add: @Sendable (CFDictionary) -> OSStatus
    public var update: @Sendable (CFDictionary, CFDictionary) -> OSStatus
    public var delete: @Sendable (CFDictionary) -> OSStatus
    public var copyMatching: @Sendable (CFDictionary, UnsafeMutablePointer<CFTypeRef?>) -> OSStatus

    public init(add: @escaping @Sendable (CFDictionary) -> OSStatus,
                update: @escaping @Sendable (CFDictionary, CFDictionary) -> OSStatus,
                delete: @escaping @Sendable (CFDictionary) -> OSStatus,
                copyMatching: @escaping @Sendable (CFDictionary, UnsafeMutablePointer<CFTypeRef?>) -> OSStatus) {
        self.add = add
        self.update = update
        self.delete = delete
        self.copyMatching = copyMatching
    }

    public static let system = KeychainOperations(
        add: { SecItemAdd($0, nil) }, update: { SecItemUpdate($0, $1) }, delete: { SecItemDelete($0) },
        copyMatching: { SecItemCopyMatching($0, $1) })
}

/// Keys as Keychain generic passwords: one item per provider, never synchronized, readable only on
/// this device. The item's generic attribute holds the origin the key was entered for, as a
/// versioned `KeyLabel` (§4.4).
///
/// Replacing a key or changing its accessibility updates the item in place, so a Keychain failure
/// leaves the earlier key as it was; nothing is deleted first.
public struct KeychainCredentialStore: CredentialStore {
    public static let defaultService = "com.tinatsntx.pendantkeeper.ai-keys"

    public let service: String
    /// Extra attributes for adding an item, and for finding, reading and deleting one. The app passes
    /// `kSecUseDataProtectionKeychain` to both; macOS tests pass a temporary file keychain
    /// (`kSecUseKeychain` to add, `kSecMatchSearchList` to find) so they never touch the login keychain.
    private let addAttributes: [String: KeychainValue]
    private let searchAttributes: [String: KeychainValue]
    private let operations: KeychainOperations

    /// A Sendable wrapper for the few Keychain values a query needs.
    public struct KeychainValue: @unchecked Sendable {
        public let value: AnyObject
        public init(_ value: AnyObject) { self.value = value }
    }

    public init(service: String = KeychainCredentialStore.defaultService, addAttributes: [String: KeychainValue] = [:],
                searchAttributes: [String: KeychainValue] = [:], operations: KeychainOperations = .system) {
        self.service = service
        self.addAttributes = addAttributes
        self.searchAttributes = searchAttributes
        self.operations = operations
    }

    /// The app's store: the data-protection keychain.
    public static func app() -> KeychainCredentialStore {
        let dataProtection = [kSecUseDataProtectionKeychain as String: KeychainValue(kCFBooleanTrue)]
        return KeychainCredentialStore(addAttributes: dataProtection, searchAttributes: dataProtection)
    }

    private func baseQuery(provider: String, adding: Bool = false) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: provider,
            kSecAttrSynchronizable as String: kCFBooleanFalse as Any,
        ]
        for (name, value) in adding ? addAttributes : searchAttributes { query[name] = value.value }
        return query
    }

    private static func accessibleValue(_ accessibility: KeyAccessibility) -> CFString {
        accessibility == .afterFirstUnlockThisDeviceOnly
            ? kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly : kSecAttrAccessibleWhenUnlockedThisDeviceOnly
    }

    public func save(_ key: APIKey, provider: String, origin: KeyOrigin, accessibility: KeyAccessibility) throws {
        let attributes: [String: Any] = [
            kSecValueData as String: Data(key.secret.utf8),
            kSecAttrGeneric as String: Data(KeyLabel.text(for: origin).utf8),
            kSecAttrAccessible as String: Self.accessibleValue(accessibility),
            kSecAttrLabel as String: "Pendant Keeper AI key",
        ]
        // Replace in place, so a refused update keeps the earlier key.
        var status = operations.update(baseQuery(provider: provider) as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            let item = baseQuery(provider: provider, adding: true).merging(attributes) { $1 }
            status = operations.add(item as CFDictionary)
        }
        guard status == errSecSuccess else {
            AILog.notice(.keys, "key not saved", .status(Int(status)))
            throw CredentialStoreError("The Keychain refused the key (status \(status)).")
        }
    }

    public func changeAccessibility(provider: String, origin: KeyOrigin, to accessibility: KeyAccessibility) throws {
        // Only a key labelled with exactly this origin: a legacy label is never widened.
        guard case .saved(let current) = try status(provider: provider, origin: origin), current != accessibility else { return }
        let attributes = [kSecAttrAccessible as String: Self.accessibleValue(accessibility)]
        let status = operations.update(baseQuery(provider: provider) as CFDictionary, attributes as CFDictionary)
        guard status == errSecSuccess else {
            AILog.notice(.keys, "key class not changed", .status(Int(status)))
            throw CredentialStoreError("The Keychain could not change when the key can be read (status \(status)).")
        }
    }

    public func restrictToUnlocked(provider: String) throws {
        let attributes = [kSecAttrAccessible as String: Self.accessibleValue(.whenUnlockedThisDeviceOnly)]
        let status = operations.update(baseQuery(provider: provider) as CFDictionary, attributes as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            AILog.notice(.keys, "key class not changed", .status(Int(status)))
            throw CredentialStoreError("The Keychain could not change when the key can be read (status \(status)).")
        }
    }

    /// Lists this service's items by their attributes only: the keys themselves are not read.
    public func storedKeys() throws -> [String: KeyAccessibility] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrSynchronizable as String: kCFBooleanFalse as Any,
            kSecReturnAttributes as String: kCFBooleanTrue as Any,
            kSecMatchLimit as String: kSecMatchLimitAll,
        ]
        for (name, value) in searchAttributes { query[name] = value.value }
        var result: CFTypeRef?
        let status = operations.copyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return [:] }
        guard status == errSecSuccess, let items = result as? [[String: Any]] else {
            AILog.notice(.keys, "keys not listed", .status(Int(status)))
            throw CredentialStoreError("The Keychain could not list the keys (status \(status)).")
        }
        var keys: [String: KeyAccessibility] = [:]
        for item in items {
            guard let provider = item[kSecAttrAccount as String] as? String else { continue }
            keys[provider] = Self.accessibility(item[kSecAttrAccessible as String] as? String)
        }
        return keys
    }

    private static func accessibility(_ accessible: String?) -> KeyAccessibility {
        accessible == (kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String) ? .afterFirstUnlockThisDeviceOnly : .whenUnlockedThisDeviceOnly
    }

    public func key(provider: String, origin: KeyOrigin) throws -> APIKey? {
        guard let (data, label, _) = try read(provider: provider), label == .origin(origin) else { return nil }
        return String(data: data, encoding: .utf8).flatMap(APIKey.init)
    }

    /// Reads the item's attributes only, never the key, so it works while the phone is locked.
    public func status(provider: String, origin: KeyOrigin) throws -> KeyStatus {
        guard let (label, accessibility) = try readAttributes(provider: provider) else { return .none }
        switch label {
        case .origin(let stored): return stored == origin ? .saved(accessibility: accessibility) : .savedForOtherOrigin
        case .legacy: return .mustBeEnteredAgain
        case .invalid: return .savedForOtherOrigin
        }
    }

    public func remove(provider: String) throws {
        let status = operations.delete(baseQuery(provider: provider) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            AILog.notice(.keys, "key not removed", .status(Int(status)))
            throw CredentialStoreError("The Keychain could not remove the key (status \(status)).")
        }
    }

    /// The key, the label of the origin it was saved for and its class.
    private func read(provider: String) throws -> (Data, KeyLabel.Parsed, KeyAccessibility)? {
        var query = baseQuery(provider: provider)
        query[kSecReturnData as String] = kCFBooleanTrue
        query[kSecReturnAttributes as String] = kCFBooleanTrue
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = operations.copyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let attributes = result as? [String: Any],
              let data = attributes[kSecValueData as String] as? Data else {
            AILog.notice(.keys, "key not read", .status(Int(status)))
            throw CredentialStoreError("The Keychain could not read the key (status \(status)).")
        }
        let (origin, accessibility) = Self.originAndAccessibility(attributes)
        return (data, origin, accessibility)
    }

    /// The label of the origin a key was saved for and its class, from the item's attributes alone
    /// (`kSecReturnAttributes`, never `kSecReturnData`).
    private func readAttributes(provider: String) throws -> (KeyLabel.Parsed, KeyAccessibility)? {
        var query = baseQuery(provider: provider)
        query[kSecReturnAttributes as String] = kCFBooleanTrue
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = operations.copyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let attributes = result as? [String: Any] else {
            AILog.notice(.keys, "key attributes not read", .status(Int(status)))
            throw CredentialStoreError("The Keychain could not read the key's details (status \(status)).")
        }
        return Self.originAndAccessibility(attributes)
    }

    private static func originAndAccessibility(_ attributes: [String: Any]) -> (KeyLabel.Parsed, KeyAccessibility) {
        let label = (attributes[kSecAttrGeneric as String] as? Data).flatMap { String(data: $0, encoding: .utf8) }.map(KeyLabel.parse) ?? .invalid
        return (label, accessibility(attributes[kSecAttrAccessible as String] as? String))
    }
}
#endif
