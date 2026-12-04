import Foundation
import Testing
@testable import PendantModels
#if canImport(Security)
import Security
#endif

// Repros for the round-3 review of PR 20 (2900b44), kept as regression tests. Each fails on 2900b44
// and passes with the fix.

#if canImport(Security)
/// Finding 1: 2900b44 still trusted a legacy (unversioned) label without a zone. The base build
/// decoded the host twice, so a key entered for `http://[fd00::1%2531]:8080` (interface index 31)
/// was labelled `http://[fd00::11]:8080`, the label of a different address. Every legacy label now
/// must be entered again: never sent, never widened.
@Suite struct EveryLegacyLabelTests {
    private static let key = "sk-synthetic-TEST-0301"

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

    private static func spec(_ baseURL: String) throws -> ProviderSpec {
        let config = """
            { "schema": 1, "providers": [
              { "id": "mac", "kind": "openai-chat-completions", "name": "Mac", "baseURL": "\(baseURL)", "auth": "bearer",
                "models": [{ "id": "m", "context": 100000 }] } ] }
            """
        return try #require(ModelCatalog.resolve(defaults: Data(config.utf8), user: nil).provider("mac"))
    }

    /// The reviewer's probe: the label the base wrote for `fd00::1%31` is never sent to `fd00::11`,
    /// nor to `fd00::1%31`, and AI settings asks for the key again.
    @Test func theAmbiguousIPv6LabelIsNeverSent() throws {
        let fake = FakeKeychain()
        let store = KeychainCredentialStore(service: "test", operations: fake.operations)
        Self.addLegacy(fake, provider: "mac", label: "http://[fd00::11]:8080")
        let other = try zonedOrigin("http://[fd00::11]:8080")
        let entered = try zonedOrigin("http://[fd00::1%2531]:8080")
        for origin in [other, entered] {
            #expect(try store.key(provider: "mac", origin: origin) == nil, "\(origin)")
            #expect(try store.status(provider: "mac", origin: origin) == .mustBeEnteredAgain, "\(origin)")
        }
        #expect(store.providersWithKeys([try Self.spec("http://[fd00::11]:8080")]).isEmpty)
    }

    /// Legacy cloud and home-network labels too: nothing without the version prefix is trusted.
    @Test func noLegacyLabelIsTrusted() throws {
        let fake = FakeKeychain()
        let store = KeychainCredentialStore(service: "test", operations: fake.operations)
        let cases: [(provider: String, label: String, origin: String)] = [
            ("cloud", "https://api.example.invalid:443", "https://api.example.invalid"),
            ("home", "http://[fd12:3456::1]:8080", "http://[fd12:3456::1]:8080"),
            ("lan", "http://192.168.1.20:11434", "http://192.168.1.20:11434"),
        ]
        for (provider, label, text) in cases {
            Self.addLegacy(fake, provider: provider, label: label)
            let origin = try zonedOrigin(text)
            #expect(try store.key(provider: provider, origin: origin) == nil, "\(label)")
            #expect(try store.status(provider: provider, origin: origin) == .mustBeEnteredAgain, "\(label)")
        }
    }

    /// A legacy key is never widened, and one readable after the first unlock is narrowed, even when
    /// a background-enabled feature routes to its provider at that exact origin.
    @Test func reconciliationNeverWidensALegacyKey() throws {
        let fake = FakeKeychain()
        let store = KeychainCredentialStore(service: "test", operations: fake.operations)
        Self.addLegacy(fake, provider: "mac", label: "http://[fd00::11]:8080", accessible: kSecAttrAccessibleWhenUnlockedThisDeviceOnly)
        Self.addLegacy(fake, provider: "lan", label: "http://192.168.1.20:8080", accessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly)
        let config = """
            { "schema": 1, "monthlyBudgetUSD": 5, "providers": [
              { "id": "apple", "kind": "apple-foundation-models", "name": "Apple", "models": [{ "id": "system", "context": 4096 }] },
              { "id": "mac", "kind": "openai-chat-completions", "name": "Mac", "baseURL": "http://[fd00::11]:8080/v1", "auth": "bearer",
                "models": [{ "id": "m", "context": 100000, "price": { "in": 0, "out": 0 } }] },
              { "id": "lan", "kind": "openai-chat-completions", "name": "LAN", "baseURL": "http://192.168.1.20:8080/v1", "auth": "bearer",
                "models": [{ "id": "m", "context": 100000, "price": { "in": 0, "out": 0 } }] } ],
              "routes": { "ask": ["mac/m", "apple/system"], "suggestions": ["lan/m", "apple/system"] } }
            """
        let catalog = try ModelCatalog.resolve(defaults: Data(config.utf8), user: nil)
        let open = FeaturePolicy(allowHomeNetwork: true, allowCloud: true, allowOffDeviceInBackground: true)
        try store.reconcileAccessibility(catalog: catalog, policies: [.ask: open, .suggestions: open])
        #expect(try store.storedKeys() == ["mac": .whenUnlockedThisDeviceOnly, "lan": .whenUnlockedThisDeviceOnly])
    }
}
#endif

/// Finding 2: one send decision could combine two policy revisions. Both scene verdicts now come from
/// one snapshot, read once.
@Suite struct OnePolicySnapshotTests {
    /// The reviewer's probe: the first read allows cloud, every later read revokes it. 2900b44 read
    /// the switches twice and answered "send" in the foreground and "feature not allowed" in the
    /// background, mixing the two. Now one read answers both.
    @Test func bothVerdictsComeFromOneRead() async throws {
        let config = #"{"schema":1,"providers":[{"id":"stub","kind":"openai-chat-completions","name":"Stub","baseURL":"https://review.invalid/v1","auth":"bearer","models":[{"id":"m","context":4096}]}]}"#
        let spec = try #require(ModelCatalog.resolve(defaults: Data(config.utf8), user: nil).provider("stub"))
        let reads = PolicyReads(first: [.ask: FeaturePolicy(allowCloud: true)], later: [.ask: .onDeviceOnly])
        let gate = OutboundGate(policies: { reads.read() }, marks: FixedPrivacyMarks(privateIDs: []))
        let verdicts = await gate.verdicts(provider: spec, url: try #require(spec.baseURL),
                                           purpose: .feature(.ask, background: false, sources: .ownerTextOnly))
        #expect(reads.count == 1)
        #expect(verdicts.foreground == nil)
        #expect(verdicts.background == .backgroundNotAllowed)
    }

    /// Setup never reads the switches, and a recording source reads the marks once for both states.
    @Test func setupReadsNoSwitchesAndMarksAreReadOnce() async throws {
        let config = #"{"schema":1,"providers":[{"id":"stub","kind":"openai-chat-completions","name":"Stub","baseURL":"https://review.invalid/v1","auth":"bearer","models":[{"id":"m","context":4096}]}]}"#
        let spec = try #require(ModelCatalog.resolve(defaults: Data(config.utf8), user: nil).provider("stub"))
        let url = try #require(spec.baseURL)
        let reads = PolicyReads(first: [.ask: FeaturePolicy(allowCloud: true, allowOffDeviceInBackground: true)], later: [:])
        let marks = CountingMarks(privateIDs: ["r2"])
        let gate = OutboundGate(policies: { reads.read() }, marks: marks)
        let setup = await gate.verdicts(provider: spec, url: url, purpose: .setup(background: false))
        #expect(setup == OutboundGate.Verdicts(foreground: nil, background: .setupNotForeground))
        #expect(reads.count == 0)
        let verdicts = await gate.verdicts(provider: spec, url: url, purpose: .feature(.ask, background: false, sources: .recordings(["r2"])))
        #expect(verdicts.foreground == .privateMaterial)
        #expect(verdicts.background == .privateMaterial)
        #expect(reads.count == 1)
        #expect(marks.count == 1)
    }
}

final class PolicyReads: @unchecked Sendable {
    private let lock = NSLock()
    private var reads = 0
    private let first: [Feature: FeaturePolicy]
    private let later: [Feature: FeaturePolicy]

    init(first: [Feature: FeaturePolicy], later: [Feature: FeaturePolicy]) {
        self.first = first
        self.later = later
    }

    func read() -> [Feature: FeaturePolicy] {
        lock.lock()
        defer { lock.unlock() }
        reads += 1
        return reads == 1 ? first : later
    }

    var count: Int { lock.lock(); defer { lock.unlock() }; return reads }
}

final class CountingMarks: PrivacyMarks, @unchecked Sendable {
    private let lock = NSLock()
    private var reads = 0
    let privateIDs: Set<String>

    init(privateIDs: Set<String>) { self.privateIDs = privateIDs }

    func privateRecordings(among ids: Set<String>) async -> Set<String> {
        record()
        return ids.intersection(privateIDs)
    }

    private func record() { lock.lock(); reads += 1; lock.unlock() }

    var count: Int { lock.lock(); defer { lock.unlock() }; return reads }
}
