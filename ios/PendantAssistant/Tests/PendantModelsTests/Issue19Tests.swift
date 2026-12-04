import Foundation
import Testing
#if canImport(Security)
import Security
#endif
@testable import PendantModels
import PendantModelsTesting

// Repros for issue 19, the findings left open by the third review of PR 18. Each test fails on
// 9f5298f and passes with the fix.

/// Finding 1: a pending tool call takes memory even when all its fields are empty, so the number of
/// pending calls is capped and each one counts a fixed overhead against the byte budget.
@Suite struct PendingToolCallBoundTests {
    private func openAIEvent(_ calls: String) -> ServerSentEvent {
        ServerSentEvent(data: #"{"choices":[{"index":0,"delta":{"tool_calls":[\#(calls)]}}]}"#)
    }

    /// The reviewer's probe: tool-call deltas with only an index. Each opened a dictionary slot that
    /// counted nothing against the budget and sent no event, so nothing pushed back.
    @Test func openAIEmptyCallsAreCapped() throws {
        var decoder = OpenAIStreamDecoder()
        var failedAt: Int?
        for index in 0..<10_000 {
            do {
                #expect(try decoder.decode(openAIEvent(#"{"index":\#(index)}"#)).isEmpty)
            } catch {
                #expect(error as? ModelError == .responseTooLarge)
                failedAt = index
                break
            }
        }
        // 64 pending calls are allowed; the 65th fails.
        #expect(failedAt == 64)
    }

    /// The same flood in one chunk: every call in one event's array.
    @Test func openAIEmptyCallsInOneEventAreCapped() throws {
        var decoder = OpenAIStreamDecoder()
        let calls = (0..<10_000).map { #"{"index":\#($0)}"# }.joined(separator: ",")
        #expect(throws: ModelError.responseTooLarge) { _ = try decoder.decode(openAIEvent(calls)) }
        var allowed = OpenAIStreamDecoder()
        let sixtyFour = (0..<64).map { #"{"index":\#($0),"id":"c\#($0)","function":{"name":"f"}}"# }.joined(separator: ",")
        #expect(try allowed.decode(openAIEvent(sixtyFour)).isEmpty)
        let finished = try allowed.decode(ServerSentEvent(data: "[DONE]"))
        #expect(finished.filter { if case .toolCall = $0 { true } else { false } }.count == 64)
    }

    /// Each pending call counts a fixed overhead, so calls whose text alone fills the budget exactly
    /// no longer fit.
    @Test func eachPendingCallCountsAnOverhead() throws {
        let perCall = (1 << 20) / 64
        var decoder = OpenAIStreamDecoder()
        var failure: Error?
        for index in 0..<64 {
            // id "", name "f" (1 byte), arguments perCall - 1 bytes: 1 MiB of text in all.
            let arguments = String(repeating: "a", count: perCall - 1)
            do {
                _ = try decoder.decode(openAIEvent(#"{"index":\#(index),"function":{"name":"f","arguments":"\#(arguments)"}}"#))
            } catch {
                failure = error
                break
            }
        }
        #expect(failure as? ModelError == .responseTooLarge)
    }

    @Test func anthropicEmptyBlocksAreCapped() throws {
        var decoder = AnthropicStreamDecoder()
        _ = try decoder.decode(ServerSentEvent(event: "message_start",
                                               data: #"{"type":"message_start","message":{"usage":{"input_tokens":1,"output_tokens":1}}}"#))
        var failedAt: Int?
        for index in 0..<10_000 {
            let start = #"{"type":"content_block_start","index":\#(index),"content_block":{"type":"tool_use","id":"","name":""}}"#
            do {
                #expect(try decoder.decode(ServerSentEvent(event: "content_block_start", data: start)).isEmpty)
            } catch {
                #expect(error as? ModelError == .responseTooLarge)
                failedAt = index
                break
            }
        }
        #expect(failedAt == 64)
    }

    /// A finished call frees its slot, so a long answer with many calls in turn still works.
    @Test func finishedCallsFreeTheirSlots() throws {
        var decoder = AnthropicStreamDecoder()
        for index in 0..<500 {
            let start = #"{"type":"content_block_start","index":\#(index),"content_block":{"type":"tool_use","id":"t\#(index)","name":"f"}}"#
            #expect(try decoder.decode(ServerSentEvent(event: "content_block_start", data: start)).isEmpty)
            let stop = #"{"type":"content_block_stop","index":\#(index)}"#
            #expect(try decoder.decode(ServerSentEvent(event: "content_block_stop", data: stop)).count == 1)
        }
    }
}

/// Also noted in finding 1: the pipe queued one event past its limit. It is now strict: a send waits
/// before queueing while the event would take the queue past the limit, unless the queue is empty.
@Suite struct StrictEventPipeTests {
    final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        func increment() { lock.lock(); value += 1; lock.unlock() }
        var count: Int { lock.lock(); defer { lock.unlock() }; return value }
    }

    @Test func theQueueNeverPassesItsLimit() async throws {
        let pipe = EventPipe<Int>(limit: 100, size: { $0 })
        let started = Counter()
        let producer = Task {
            for _ in 0..<10 {
                started.increment()
                try await pipe.send(40)
            }
            pipe.finish()
        }
        // Two 40-byte events fit; the third waits without being queued.
        // Up to 10 s: a loaded machine can be slow to start the producer.
        for _ in 0..<2_000 where started.count < 3 { try await Task.sleep(nanoseconds: 5_000_000) }
        try await Task.sleep(nanoseconds: 50_000_000)
        #expect(started.count == 3)
        #expect(pipe.pendingBytes <= 100, "queued \(pipe.pendingBytes)")
        var received: [Int] = []
        while let value = try await pipe.next() {
            received.append(value)
            #expect(pipe.pendingBytes <= 100, "queued \(pipe.pendingBytes)")
        }
        #expect(received == Array(repeating: 40, count: 10))
        try await producer.value
    }

    /// An event larger than the limit still goes through alone, so the producer never deadlocks.
    @Test func anOversizedEventGoesThroughAlone() async throws {
        let pipe = EventPipe<Int>(limit: 100, size: { $0 })
        let producer = Task {
            try await pipe.send(10)
            try await pipe.send(150)
            try await pipe.send(10)
            pipe.finish()
        }
        var received: [Int] = []
        try await Task.sleep(nanoseconds: 20_000_000)
        #expect(pipe.pendingBytes <= 100)
        while let value = try await pipe.next() { received.append(value) }
        #expect(received == [10, 150, 10])
        try await producer.value
    }
}

/// Finding 3: a provider whose only model has no price is never used off the phone, so its key is
/// not widened. The widening rule reuses the router's own checks.
@Suite struct WideningUsesTheRouterChecksTests {
    private static let config = """
        { "schema": 1, "monthlyBudgetUSD": 5,
          "providers": [
            { "id": "apple", "kind": "apple-foundation-models", "name": "Apple", "models": [{ "id": "system", "context": 4096 }] },
            { "id": "cloud", "kind": "anthropic-messages", "name": "Cloud", "baseURL": "https://api.example.invalid", "auth": "x-api-key",
              "models": [{ "id": "big", "context": 200000, "price": { "in": 2, "out": 10 } },
                         { "id": "free", "context": 200000, "price": { "in": 0, "out": 0 } }] },
            { "id": "unpriced", "kind": "anthropic-messages", "name": "Unpriced", "baseURL": "https://other.example.invalid",
              "auth": "x-api-key", "models": [{ "id": "mystery", "context": 200000 }] },
            { "id": "mac", "kind": "openai-chat-completions", "name": "Mac", "baseURL": "http://studio.local:11434/v1",
              "auth": "bearer", "price": { "in": 0, "out": 0 }, "models": [{ "id": "llama", "context": 32000 }] } ],
          "routes": { "ask": ["apple/system"] } }
        """

    private static let everything: [Feature: FeaturePolicy] = [
        .ask: FeaturePolicy(allowHomeNetwork: true, allowCloud: true, allowOffDeviceInBackground: true)]

    private func catalog(_ route: [String]) throws -> ModelCatalog {
        var catalog = try ModelCatalog.resolve(defaults: Data(Self.config.utf8), user: nil)
        catalog.routes[.ask] = route.map { ModelRef($0)! }
        return catalog
    }

    /// The reviewer's probe: the router skips the only model with `.priceUnknown`, so the key stays
    /// unlocked-only.
    @Test func anUnpricedOnlyModelIsNotWidened() async throws {
        let catalog = try catalog(["unpriced/mystery", "apple/system"])
        let registry = ModelRegistry(catalog: catalog, factories: scriptedFactories())
        let decision = await ModelRouter(registry: registry, state: RoutingState(policies: Self.everything, savedCredentials: ["unpriced"]))
            .decide(RoutingContext(feature: .ask, background: true))
        #expect(decision.skipped.map(\.reason) == [.priceUnknown])
        #expect(catalog.providersUsedInBackground(policies: Self.everything).isEmpty)
        #expect(registry.providersUsedInBackground(policies: Self.everything).isEmpty)
        #expect(catalog.keyAccessibility(for: "unpriced", policies: Self.everything) == .whenUnlockedThisDeviceOnly)
        let store = InMemoryCredentialStore()
        let key = try #require(APIKey("sk-synthetic-TEST-0019"))
        try store.save(key, provider: "unpriced", origin: try #require(catalog.provider("unpriced")?.keyOrigin),
                       accessibility: .afterFirstUnlockThisDeviceOnly)
        try store.reconcileAccessibility(registry: registry, policies: Self.everything)
        #expect(try store.storedKeys() == ["unpriced": .whenUnlockedThisDeviceOnly])
    }

    /// An unpriced model before a priced one on the same provider does not hide the priced one.
    @Test func aPricedModelOfTheSameProviderIsStillWidened() throws {
        let catalog = try catalog(["cloud/big", "apple/system"])
        #expect(catalog.providersUsedInBackground(policies: Self.everything) == ["cloud"])
    }

    /// The widening rule against the router, on every route of up to three entries, every set of
    /// switches and every kind of skip.
    ///
    /// With every changeable input set to allow (keys saved, nothing spent, every adapter reachable,
    /// no Private text, no capability needed), the providers the router would use off the phone in
    /// the background are exactly the providers widened. With those inputs set to refuse, the router
    /// uses a subset of them: keys, spending and reachability change at any time, so a provider that
    /// may become usable keeps its key readable.
    @Test func wideningMatchesTheRouterForEverySkipReason() async throws {
        let entries = ["apple/system", "cloud/big", "cloud/free", "unpriced/mystery", "mac/llama", "gone/model", "cloud/missing"]
        var routes: [[String]] = [[]]
        for _ in 0..<3 { routes = routes.flatMap { route in entries.filter { !route.contains($0) }.map { route + [$0] } + [route] } }
        let policies: [[Feature: FeaturePolicy]] = [
            Self.everything,
            [.ask: FeaturePolicy(allowCloud: true, allowOffDeviceInBackground: true)],
            [.ask: FeaturePolicy(allowHomeNetwork: true, allowOffDeviceInBackground: true)],
            [.ask: FeaturePolicy(allowHomeNetwork: true, allowCloud: true)],
        ]
        let allKinds = scriptedFactories()
        var noOpenAI = allKinds
        noOpenAI[ProviderKind.openAIChatCompletions] = nil
        let restrictive = RoutingState(savedCredentials: [], monthlySpendUSD: ["cloud": 50])
        var seen: Set<String> = []
        func name(_ reason: SkipReason) -> String {
            switch reason {
            case .localityNotAllowed: "localityNotAllowed"
            case .notCapable: "notCapable"
            case .unreachable: "unreachable"
            default: "\(reason)"
            }
        }
        // Each route is also probed through a display-only catalog (the owner's settings unreadable),
        // which widens nothing and lets no off-phone model answer, so the probe reaches `.settingsUnreadable`.
        for route in Set(routes.map { $0.joined(separator: ",") }) where !route.isEmpty {
            for displayOnly in [false, true] {
                let readable = try catalog(route.split(separator: ",").map(String.init))
                let catalog = displayOnly ? readable.boundForDisplayOnly(readUnder: 0) : readable
                for factories in [allKinds, noOpenAI] {
                    for policy in policies {
                        let widened = ModelRegistry(catalog: catalog, factories: factories).providersUsedInBackground(policies: policy)
                        // Every changeable input allows: the same set.
                        let permissive = RoutingState(policies: policy, savedCredentials: ["cloud", "unpriced", "mac"])
                        let open = await ModelRouter(registry: ModelRegistry(catalog: catalog, factories: factories), state: permissive)
                            .decide(RoutingContext(feature: .ask, background: true))
                        open.skipped.forEach { seen.insert(name($0.reason)) }
                        let routed = Set(open.candidates.filter { $0.locality.leavesPhone }.map(\.provider.id))
                        #expect(widened == routed, "\(route) \(policy)")
                        // Every changeable input refuses: a subset.
                        var refusing = restrictive
                        refusing.policies = policy
                        // Keys saved, but the priced cloud model is past its budget.
                        var spent = permissive
                        spent.monthlySpendUSD = ["cloud": 50]
                        for (context, unreachable) in [
                            (RoutingContext(feature: .ask, background: true), ["cloud": "down", "unpriced": "down", "mac": "asleep"]),
                            (RoutingContext(feature: .ask, background: true, includesPrivateMaterial: true), [:]),
                            (RoutingContext(feature: .ask, background: true, requirements: ModelRequirements(tools: true, minContextTokens: 1_000_000)), [:]),
                        ] {
                            var restricted = factories
                            if !unreachable.isEmpty {
                                for (kind, factory) in scriptedFactories(unavailable: unreachable) where restricted[kind] != nil { restricted[kind] = factory }
                            }
                            for state in [refusing, spent, permissive] {
                                let decision = await ModelRouter(registry: ModelRegistry(catalog: catalog, factories: restricted), state: state)
                                    .decide(context)
                                decision.skipped.forEach { seen.insert(name($0.reason)) }
                                let used = Set(decision.candidates.filter { $0.locality.leavesPhone }.map(\.provider.id))
                                #expect(used.isSubset(of: widened), "\(route) \(policy) \(context)")
                            }
                        }
                    }
                }
            }
        }
        // The probe reached every skip reason the router has.
        #expect(seen == ["unknownModel", "awayFromPhone", "noAdapter", "notConfigured", "privateMaterial", "localityNotAllowed",
                         "backgroundNotAllowed", "notCapable", "overBudget", "priceUnknown", "unreachable", "settingsUnreadable"])
    }
}

/// Finding 5: an IPv6 zone keeps its case, and an embedded IPv4 address is accepted only last.
@Suite struct IPv6ZoneAndEmbeddedIPv4Tests {
    @Test func aZoneKeepsItsCase() throws {
        #expect(KeyOrigin.normalize(host: "[FE80::1%En0]") == "fe80::1%En0")
        #expect(KeyOrigin.normalize(host: "[fe80::1%eth0]") != KeyOrigin.normalize(host: "[fe80::1%ETH0]"))
        #expect(KeyOrigin.canonicalIPv6("FE80:0:0:0:0:0:0:1%Wlan0") == "fe80::1%Wlan0")
        #if canImport(Darwin)
        let url = try #require(URL(string: "http://[FE80::1%25En0]:8080"))
        let zoned = try #require(KeyOrigin(url: url))
        #expect(zoned.host == "fe80::1%En0")
        #expect(KeyOrigin(zoned.description) == zoned)
        #endif
    }

    @Test func anEmbeddedIPv4AddressMustBeLast() throws {
        // The reviewer's probe: a dotted part before "::".
        #expect(KeyOrigin.normalize(host: "[1.2.3.4::]") == nil)
        #expect(KeyOrigin.normalize(host: "[::1.2.3.4:5]") == nil)
        #expect(KeyOrigin.normalize(host: "[1:2:3:4:5:6:1.2.3.4::]") == nil)
        #expect(KeyOrigin.normalize(host: "[1:2:3:4:5:1.2.3.4::]") == nil)
        // In the final position it is still accepted.
        #expect(KeyOrigin.normalize(host: "[::ffff:192.0.2.1]") == "::ffff:c000:201")
        #expect(KeyOrigin.normalize(host: "[1:2:3:4:5:6:1.2.3.4]") == "1:2:3:4:5:6:102:304")
        #expect(KeyOrigin.normalize(host: "[::1.2.3.4]") == "::102:304")
    }
}

#if canImport(Security)
/// Finding 4: reconciliation and status read attributes only, and a refused update is reported.
@Suite struct ReconciliationReadsMetadataOnlyTests {
    private static let config = """
        { "schema": 1, "monthlyBudgetUSD": 5,
          "providers": [
            { "id": "apple", "kind": "apple-foundation-models", "name": "Apple", "models": [{ "id": "system", "context": 4096 }] },
            { "id": "cloud", "kind": "anthropic-messages", "name": "Cloud", "baseURL": "https://api.example.invalid", "auth": "x-api-key",
              "models": [{ "id": "big", "context": 200000, "price": { "in": 2, "out": 10 } }] } ],
          "routes": { "ask": ["cloud/big", "apple/system"] } }
        """
    private static let backgroundOn: [Feature: FeaturePolicy] = [.ask: FeaturePolicy(allowCloud: true, allowOffDeviceInBackground: true)]

    /// The reviewer's probe: the phone is locked, so the Keychain refuses to read an unlocked-only
    /// key's value, though its attributes can still be read. Reconciliation needs only the attributes:
    /// the eligible key is widened, and nothing reads its value.
    @Test func aRefusedValueReadDoesNotStopWidening() throws {
        let catalog = try ModelCatalog.resolve(defaults: Data(Self.config.utf8), user: nil)
        let fake = FakeKeychain()
        let store = KeychainCredentialStore(service: "test", operations: fake.operations)
        let origin = try #require(catalog.provider("cloud")?.keyOrigin)
        try store.save(try #require(APIKey("sk-synthetic-TEST-0042")), provider: "cloud", origin: origin, accessibility: .whenUnlockedThisDeviceOnly)
        fake.refuseValueReads = true
        try store.reconcileAccessibility(catalog: catalog, policies: Self.backgroundOn)
        #expect(try store.status(provider: "cloud", origin: origin) == .saved(accessibility: .afterFirstUnlockThisDeviceOnly))
        #expect(fake.valueReads == 0)
        // Widened, the key can now be read while the phone is locked.
        #expect(try store.key(provider: "cloud", origin: origin) != nil)
    }

    /// Status is attributes only, for the moved-origin path too.
    @Test func statusNeverReadsTheValue() throws {
        let fake = FakeKeychain()
        let store = KeychainCredentialStore(service: "test", operations: fake.operations)
        let home = try #require(KeyOrigin("https://api.example.invalid"))
        let moved = try #require(KeyOrigin("https://api.example.invalid:8443"))
        try store.save(try #require(APIKey("sk-synthetic-TEST-0043")), provider: "cloud", origin: home, accessibility: .whenUnlockedThisDeviceOnly)
        fake.refuseValueReads = true
        #expect(try store.status(provider: "cloud", origin: home) == .saved(accessibility: .whenUnlockedThisDeviceOnly))
        #expect(try store.status(provider: "cloud", origin: moved) == .savedForOtherOrigin)
        #expect(try store.status(provider: "absent", origin: home) == KeyStatus.none)
        #expect(fake.valueReads == 0)
    }

    /// A refused update or a refused status read is reported as a failure, not as success.
    @Test func aRefusedUpdateIsReported() throws {
        let catalog = try ModelCatalog.resolve(defaults: Data(Self.config.utf8), user: nil)
        let fake = FakeKeychain()
        let store = KeychainCredentialStore(service: "test", operations: fake.operations)
        let origin = try #require(catalog.provider("cloud")?.keyOrigin)
        try store.save(try #require(APIKey("sk-synthetic-TEST-0044")), provider: "cloud", origin: origin, accessibility: .whenUnlockedThisDeviceOnly)
        fake.failUpdates = true
        #expect(throws: CredentialStoreError.self) { try store.reconcileAccessibility(catalog: catalog, policies: Self.backgroundOn) }
        fake.failUpdates = false
        fake.refuseAllReads = true
        #expect(throws: CredentialStoreError.self) { try store.reconcileAccessibility(catalog: catalog, policies: Self.backgroundOn) }
        fake.refuseAllReads = false
        try store.reconcileAccessibility(catalog: catalog, policies: Self.backgroundOn)
        #expect(try store.status(provider: "cloud", origin: origin) == .saved(accessibility: .afterFirstUnlockThisDeviceOnly))
    }
}
#endif

/// Finding 4, for any store: a status read that fails is reported, and the key is left as it was.
@Suite struct ReconciliationReportsFailuresTests {
    private static let config = """
        { "schema": 1, "monthlyBudgetUSD": 5,
          "providers": [
            { "id": "apple", "kind": "apple-foundation-models", "name": "Apple", "models": [{ "id": "system", "context": 4096 }] },
            { "id": "cloud", "kind": "anthropic-messages", "name": "Cloud", "baseURL": "https://api.example.invalid", "auth": "x-api-key",
              "models": [{ "id": "big", "context": 200000, "price": { "in": 2, "out": 10 } }] } ],
          "routes": { "ask": ["cloud/big", "apple/system"] } }
        """
    private static let backgroundOn: [Feature: FeaturePolicy] = [.ask: FeaturePolicy(allowCloud: true, allowOffDeviceInBackground: true)]

    /// A status read that fails during reconciliation leaves that key as it was: it is neither
    /// widened nor narrowed, and the failure is reported.
    @Test func aFailedStatusReadLeavesTheKeyAlone() throws {
        let catalog = try ModelCatalog.resolve(defaults: Data(Self.config.utf8), user: nil)
        let store = FailingStatusStore()
        let origin = try #require(catalog.provider("cloud")?.keyOrigin)
        try store.inner.save(try #require(APIKey("sk-synthetic-TEST-0045")), provider: "cloud", origin: origin,
                             accessibility: .afterFirstUnlockThisDeviceOnly)
        #expect(throws: CredentialStoreError.self) { try store.reconcileAccessibility(catalog: catalog, policies: Self.backgroundOn) }
        #expect(try store.storedKeys() == ["cloud": .afterFirstUnlockThisDeviceOnly])
    }
}

/// A store whose status read always fails, for reconciliation.
final class FailingStatusStore: CredentialStore, @unchecked Sendable {
    let inner = InMemoryCredentialStore()
    func save(_ key: APIKey, provider: String, origin: KeyOrigin, accessibility: KeyAccessibility) throws {
        try inner.save(key, provider: provider, origin: origin, accessibility: accessibility)
    }
    func key(provider: String, origin: KeyOrigin) throws -> APIKey? { try inner.key(provider: provider, origin: origin) }
    func status(provider: String, origin: KeyOrigin) throws -> KeyStatus { throw CredentialStoreError("refused") }
    func remove(provider: String) throws { try inner.remove(provider: provider) }
    func changeAccessibility(provider: String, origin: KeyOrigin, to accessibility: KeyAccessibility) throws {
        try inner.changeAccessibility(provider: provider, origin: origin, to: accessibility)
    }
    func storedKeys() throws -> [String: KeyAccessibility] { try inner.storedKeys() }
    func restrictToUnlocked(provider: String) throws { try inner.restrictToUnlocked(provider: provider) }
}
