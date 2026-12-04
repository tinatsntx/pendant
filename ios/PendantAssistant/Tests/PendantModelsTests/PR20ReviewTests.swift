import Foundation
import Testing
@testable import PendantModels
#if canImport(Security)
import Security
#endif

// Repros for the review of PR 20 (5ffa007), kept as regression tests. Each fails on 5ffa007 and
// passes with the fix.

/// Finding 3: `URL.host` has already decoded the zone delimiter, so `KeyOrigin` must not decode it
/// again. The expected hosts are exactly what Foundation returns for each URL, on Apple platforms and
/// on Linux Foundation 6.0 alike, with the address part in its canonical form.
@Suite struct ZoneIsDecodedOnceTests {
    /// (URL text, `URL.host` as Foundation returns it, the origin's host)
    private static let cases: [(String, String, String)] = [
        // The reviewer's probe: a numeric interface index.
        ("http://[fe80::1%2524]:8080", "fe80::1%24", "fe80::1%24"),
        // Foundation reads a bare "%" before the zone as the delimiter, so this is index 24 too.
        ("http://[fe80::1%24]:8080", "fe80::1%24", "fe80::1%24"),
        ("http://[fe80::1%En0]:8080", "fe80::1%En0", "fe80::1%En0"),
        ("http://[FE80::1%25En0]:8080", "FE80::1%En0", "fe80::1%En0"),
        // A zone that itself starts with "%25" keeps it: Foundation decoded the delimiter only.
        ("http://[fe80::1%2525En0]:8080", "fe80::1%25En0", "fe80::1%25En0"),
    ]

    @Test func theOriginHostIsTheHostFoundationReturns() throws {
        for (text, foundationHost, expected) in Self.cases {
            let url = try #require(URL(string: text), "\(text)")
            #expect(url.host == foundationHost, "\(text)")
            let origin = try #require(KeyOrigin(url: url), "\(text)")
            #expect(origin.host == expected, "\(text)")
            #expect(origin.port == 8080)
            // The label parses back to the same origin.
            #expect(KeyOrigin(origin.description) == origin, "\(text)")
        }
    }

    @Test func distinctZonesStayDistinct() throws {
        let index24 = try zonedOrigin("http://[fe80::1%2524]:8080")
        let index2 = try zonedOrigin("http://[fe80::1%252]:8080")
        let named = try zonedOrigin("http://[fe80::1%25En0]:8080")
        let lower = try zonedOrigin("http://[fe80::1%25en0]:8080")
        #expect(Set([index24, index2, named, lower]).count == 4)
    }
}

/// Finding 4: several senders waiting for room at once are each woken, in the order they waited.
@Suite struct EventPipeWaitingSendersTests {
    @Test func twoWaitingSendersAreBothDelivered() async throws {
        let received = Recorder<Int>()
        let done = Flag()
        let stream = EventPipe<Int>.stream(limit: 10, size: { _ in 10 }) { pipe in
            // Fills the queue, so both senders below must wait for room.
            try await pipe.send(0)
            async let first: Void = pipe.send(1)
            async let second: Void = pipe.send(2)
            try await first
            try await second
        }
        let reader = Task {
            // Both senders are waiting before anything is read.
            try? await Task.sleep(nanoseconds: 200_000_000)
            do {
                for try await value in stream { received.append(value) }
                done.set()
            } catch {}
        }
        for _ in 0..<500 where !done.isSet { try await Task.sleep(nanoseconds: 10_000_000) }
        reader.cancel()
        #expect(done.isSet, "the stream never finished: a waiting sender was lost")
        #expect(received.values.count == 3)
        #expect(Set(received.values) == [0, 1, 2])
        #expect(received.values.first == 0)
    }

    /// Many senders, a tight limit and a slow reader: every event arrives once, and the queue never
    /// holds more than its limit.
    @Test func manyWaitingSendersAreAllDelivered() async throws {
        let pipe = EventPipe<Int>(limit: 30, size: { _ in 10 })
        let senders = Task {
            try await withThrowingTaskGroup(of: Void.self) { group in
                for value in 0..<40 { group.addTask { try await pipe.send(value) } }
                try await group.waitForAll()
            }
            pipe.finish()
        }
        let values = Recorder<Int>()
        let overLimit = Flag()
        let done = Flag()
        let reader = Task {
            do {
                while let value = try await pipe.next() {
                    if pipe.pendingBytes > 30 { overLimit.set() }
                    values.append(value)
                    if values.values.count % 7 == 0 { try await Task.sleep(nanoseconds: 1_000_000) }
                }
                done.set()
            } catch {}
        }
        for _ in 0..<500 where !done.isSet { try await Task.sleep(nanoseconds: 10_000_000) }
        // Stops a stuck run: the reader and the senders that are still waiting are woken.
        pipe.cancel()
        reader.cancel()
        senders.cancel()
        #expect(done.isSet, "the stream never finished: a waiting sender was lost")
        #expect(!overLimit.isSet)
        #expect(values.values.sorted() == Array(0..<40))
    }
}

/// Finding 2, the label rules on every platform.
@Suite struct KeyLabelTests {
    @Test func labelsParseByVersion() throws {
        let zoned = try zonedOrigin("http://[fe80::1%25En0]:8080")
        let cloud = try #require(KeyOrigin("https://api.example.invalid"))
        #expect(KeyLabel.text(for: zoned) == "v2:http://[fe80::1%25En0]:8080")
        #expect(KeyLabel.parse(KeyLabel.text(for: zoned)) == .origin(zoned))
        #expect(KeyLabel.parse(KeyLabel.text(for: cloud)) == .origin(cloud))
        // Legacy labels: a zone, whatever its case or form, is ambiguous; none is trusted.
        for legacy in ["http://[fe80::1%25en0]:8080", "http://[fe80::1%25En0]:8080", "http://[fe80::1%251]:8080"] {
            #expect(KeyLabel.parse(legacy) == .ambiguous, "\(legacy)")
        }
        #expect(KeyLabel.parse("https://api.example.invalid:443") == .origin(cloud))
        // Not canonical, not an origin, or a versioned label that does not parse: never sent.
        #expect(KeyLabel.parse("https://api.example.invalid") == .invalid)
        #expect(KeyLabel.parse("api.example.invalid") == .invalid)
        #expect(KeyLabel.parse("v2:https://API.example.invalid:443") == .invalid)
        #expect(KeyLabel.parse("v2:") == .invalid)
        #expect(KeyLabel.parse("v3:https://api.example.invalid:443") == .invalid)
    }
}

#if canImport(Security)
/// Finding 2: keys saved by 5ffa007's base for a zoned IPv6 address lost the zone's case. Labels
/// are now versioned, and a legacy label with a zone is never trusted.
@Suite struct VersionedKeyLabelTests {
    private static let key = "sk-synthetic-TEST-0201"

    /// Writes an item the way the base build did: the bare origin text as its label.
    private static func addLegacy(_ fake: FakeKeychain, provider: String, label: String,
                                  accessible: CFString = kSecAttrAccessibleWhenUnlockedThisDeviceOnly) {
        let item: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "test", kSecAttrAccount as String: provider,
            kSecValueData as String: Data(key.utf8), kSecAttrGeneric as String: Data(label.utf8),
            kSecAttrAccessible as String: accessible,
        ]
        #expect(fake.operations.add(item as CFDictionary) == errSecSuccess)
    }

    /// The reviewer's probe: the base saved a key entered for "%En0" under "%en0". A config that now
    /// points at lowercase "%en0" must not get it.
    @Test func aLegacyZonedLabelIsNeverSent() throws {
        let fake = FakeKeychain()
        let store = KeychainCredentialStore(service: "test", operations: fake.operations)
        Self.addLegacy(fake, provider: "mac", label: "http://[fe80::1%25en0]:8080")
        let lower = try zonedOrigin("http://[fe80::1%25en0]:8080")
        let upper = try zonedOrigin("http://[fe80::1%25En0]:8080")
        #expect(try store.key(provider: "mac", origin: lower) == nil)
        #expect(try store.key(provider: "mac", origin: upper) == nil)
        #expect(try store.status(provider: "mac", origin: lower) != .saved(accessibility: .whenUnlockedThisDeviceOnly))
        #expect(try store.status(provider: "mac", origin: upper) != .saved(accessibility: .whenUnlockedThisDeviceOnly))
        #expect(store.providersWithKeys([try macSpec(baseURL: "http://[fe80::1%25en0]:8080")]).isEmpty)
        // AI settings asks the owner to enter it again.
        #expect(try store.status(provider: "mac", origin: lower) == .mustBeEnteredAgain)
        #expect(try store.status(provider: "mac", origin: upper) == .mustBeEnteredAgain)
        // Entering it again writes a versioned label, and the key is sent for that origin only.
        try store.save(try #require(APIKey(Self.key)), provider: "mac", origin: upper, accessibility: .whenUnlockedThisDeviceOnly)
        #expect(try store.key(provider: "mac", origin: upper) == APIKey(Self.key))
        #expect(try store.key(provider: "mac", origin: lower) == nil)
    }

    /// A legacy label without a zone names one destination, so it stays trusted.
    @Test func aLegacyLabelWithoutAZoneStaysTrusted() throws {
        let fake = FakeKeychain()
        let store = KeychainCredentialStore(service: "test", operations: fake.operations)
        Self.addLegacy(fake, provider: "cloud", label: "https://api.example.invalid:443")
        Self.addLegacy(fake, provider: "home", label: "http://[fd12:3456::1]:8080")
        let cloud = try #require(KeyOrigin("https://api.example.invalid"))
        let home = try #require(KeyOrigin("http://[fd12:3456:0::1]:8080"))
        #expect(try store.key(provider: "cloud", origin: cloud) == APIKey(Self.key))
        #expect(try store.status(provider: "cloud", origin: cloud) == .saved(accessibility: .whenUnlockedThisDeviceOnly))
        #expect(try store.key(provider: "home", origin: home) == APIKey(Self.key))
        // Still bound to its origin.
        #expect(try store.key(provider: "cloud", origin: try #require(KeyOrigin("https://api.example.invalid:8443"))) == nil)
        // A legacy label that is not in canonical form is not trusted either.
        Self.addLegacy(fake, provider: "odd", label: "https://API.example.invalid")
        #expect(try store.key(provider: "odd", origin: cloud) == nil)
    }

    /// A key saved now carries a versioned label, which keeps the zone's case.
    @Test func newLabelsAreVersionedAndKeepTheZone() throws {
        let fake = FakeKeychain()
        let store = KeychainCredentialStore(service: "test", operations: fake.operations)
        let upper = try zonedOrigin("http://[fe80::1%25En0]:8080")
        let lower = try zonedOrigin("http://[fe80::1%25en0]:8080")
        try store.save(try #require(APIKey(Self.key)), provider: "mac", origin: upper, accessibility: .whenUnlockedThisDeviceOnly)
        let label = try #require(fake.generic(of: "mac"))
        #expect(label.hasPrefix("v2:"))
        #expect(label.hasSuffix("[fe80::1%25En0]:8080"))
        // An earlier build reads the versioned label as no origin, so it never sends the key.
        #expect(KeyOrigin(label) == nil)
        #expect(try store.key(provider: "mac", origin: upper) == APIKey(Self.key))
        #expect(try store.status(provider: "mac", origin: upper) == .saved(accessibility: .whenUnlockedThisDeviceOnly))
        #expect(try store.key(provider: "mac", origin: lower) == nil)
        #expect(try store.status(provider: "mac", origin: lower) == .savedForOtherOrigin)
    }

    /// Reconciliation never widens a legacy zoned key, and narrows one that was readable after the
    /// first unlock.
    @Test func reconciliationNarrowsALegacyZonedKey() throws {
        let fake = FakeKeychain()
        let store = KeychainCredentialStore(service: "test", operations: fake.operations)
        Self.addLegacy(fake, provider: "mac", label: "http://[fe80::1%25en0]:8080", accessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly)
        let config = """
            { "schema": 1, "monthlyBudgetUSD": 5, "providers": [
              { "id": "apple", "kind": "apple-foundation-models", "name": "Apple", "models": [{ "id": "system", "context": 4096 }] },
              { "id": "mac", "kind": "openai-chat-completions", "name": "Mac", "baseURL": "http://[fe80::1%25en0]:8080/v1", "auth": "bearer",
                "models": [{ "id": "m", "context": 100000, "price": { "in": 0, "out": 0 } }] } ],
              "routes": { "ask": ["mac/m", "apple/system"] } }
            """
        let catalog = try ModelCatalog.resolve(defaults: Data(config.utf8), user: nil)
        let policies: [Feature: FeaturePolicy] = [.ask: FeaturePolicy(allowHomeNetwork: true, allowCloud: true, allowOffDeviceInBackground: true)]
        try store.reconcileAccessibility(catalog: catalog, policies: policies)
        #expect(try store.storedKeys() == ["mac": .whenUnlockedThisDeviceOnly])
    }

    private func macSpec(baseURL: String) throws -> ProviderSpec {
        let config = """
            { "schema": 1, "providers": [
              { "id": "mac", "kind": "openai-chat-completions", "name": "Mac", "baseURL": "\(baseURL)", "auth": "bearer",
                "models": [{ "id": "m", "context": 100000 }] } ] }
            """
        return try #require(ModelCatalog.resolve(defaults: Data(config.utf8), user: nil).provider("mac"))
    }
}
#endif

/// The origin of a URL, for these tests.
func zonedOrigin(_ text: String) throws -> KeyOrigin {
    let url = try #require(URL(string: text))
    return try #require(KeyOrigin(url: url))
}

final class Recorder<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var _values: [T] = []
    func append(_ value: T) { lock.lock(); _values.append(value); lock.unlock() }
    var values: [T] { lock.lock(); defer { lock.unlock() }; return _values }
}

final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    func set() { lock.lock(); value = true; lock.unlock() }
    var isSet: Bool { lock.lock(); defer { lock.unlock() }; return value }
}
