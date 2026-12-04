import Foundation
import Testing
@testable import PendantModels
#if canImport(Security)
import Security
#endif

// PR 18 round 3: reconciling every stored key's class, the event pipe, and the error a response past
// its memory bound fails with.

/// Finding 1: reconciliation narrows every stored key that no background-enabled feature can use,
/// including orphans from removed providers and keys saved for an origin the provider left.
@Suite struct KeyReconciliationTests {
    private let config = """
        { "schema": 1, "providers": [
          { "id": "apple", "kind": "apple-foundation-models", "name": "Apple", "models": [{ "id": "system", "context": 4096 }] },
          { "id": "cloud", "kind": "anthropic-messages", "name": "Cloud", "baseURL": "https://api.example.invalid", "auth": "x-api-key",
            "models": [{ "id": "big", "context": 200000, "price": { "in": 2, "out": 10 } }] },
          { "id": "moved", "kind": "openai-chat-completions", "name": "Moved", "baseURL": "https://new.example.invalid/v1",
            "auth": "bearer", "models": [{ "id": "m", "context": 100000, "price": { "in": 1, "out": 1 } }] } ],
          "routes": { "ask": ["cloud/big", "moved/m", "apple/system"] } }
        """
    private let background: [Feature: FeaturePolicy] = [.ask: FeaturePolicy(allowCloud: true, allowOffDeviceInBackground: true)]

    private func seeded(_ store: some CredentialStore) throws {
        let key = try #require(APIKey("sk-synthetic-TEST-0000"))
        // Widened by an earlier configuration: the provider is gone, or its origin changed since.
        try store.save(key, provider: "removed", origin: try #require(KeyOrigin("https://gone.example.invalid")), accessibility: .afterFirstUnlockThisDeviceOnly)
        try store.save(key, provider: "moved", origin: try #require(KeyOrigin("https://old.example.invalid")), accessibility: .afterFirstUnlockThisDeviceOnly)
        try store.save(key, provider: "cloud", origin: try #require(KeyOrigin("https://api.example.invalid")), accessibility: .whenUnlockedThisDeviceOnly)
    }

    private func check(_ store: some CredentialStore) throws {
        let catalog = try ModelCatalog.resolve(defaults: Data(config.utf8), user: nil)
        try seeded(store)
        try store.reconcileAccessibility(catalog: catalog, policies: background)
        #expect(try store.storedKeys() == ["removed": .whenUnlockedThisDeviceOnly, "moved": .whenUnlockedThisDeviceOnly,
                                           "cloud": .afterFirstUnlockThisDeviceOnly])
        // The reviewer's route: on device first. The cloud key is narrowed again.
        let onDeviceFirst = try ModelCatalog.resolve(defaults: Data(config.utf8),
                                                     user: Data(#"{ "schema": 1, "routes": { "ask": ["apple/system", "cloud/big"] } }"#.utf8))
        try store.reconcileAccessibility(catalog: onDeviceFirst, policies: background)
        #expect(try store.storedKeys().values.allSatisfy { $0 == .whenUnlockedThisDeviceOnly })
        // The keys themselves are untouched.
        #expect(try store.key(provider: "cloud", origin: #require(KeyOrigin("https://api.example.invalid"))) != nil)
    }

    @Test func inMemory() throws { try check(InMemoryCredentialStore()) }

    /// A build without the network adapters widens nothing, and narrows what an earlier build widened.
    @Test func aBuildWithoutAdaptersNarrowsEverything() throws {
        let store = InMemoryCredentialStore()
        try seeded(store)
        try store.changeAccessibility(provider: "cloud", origin: #require(KeyOrigin("https://api.example.invalid")), to: .afterFirstUnlockThisDeviceOnly)
        let registry = ModelRegistry(catalog: try ModelCatalog.resolve(defaults: Data(config.utf8), user: nil))
        try store.reconcileAccessibility(registry: registry, policies: background)
        #expect(try store.storedKeys().values.allSatisfy { $0 == .whenUnlockedThisDeviceOnly })
    }

    #if canImport(Security)
    @Test func keychainOperations() throws {
        let fake = FakeKeychain()
        let store = KeychainCredentialStore(service: "com.tinatsntx.pendantkeeper.tests.fake", operations: fake.operations)
        try check(store)
        // Listing never asked for a key's data.
        #expect(fake.calls.contains("list"))
    }

    @Test func keychainRoundTripWithFakeOperations() throws {
        let fake = FakeKeychain()
        try exercise(KeychainCredentialStore(service: "com.tinatsntx.pendantkeeper.tests.fake", operations: fake.operations), provider: "anthropic")
    }

    /// A Keychain that refuses one change still has every other key reconciled, then reports it.
    @Test func oneFailureDoesNotStopTheRest() throws {
        let fake = FakeKeychain()
        let store = KeychainCredentialStore(service: "com.tinatsntx.pendantkeeper.tests.fake", operations: fake.operations)
        try seeded(store)
        let catalog = try ModelCatalog.resolve(defaults: Data(config.utf8), user: nil)
        fake.failUpdates = true
        #expect(throws: CredentialStoreError.self) { try store.reconcileAccessibility(catalog: catalog, policies: [:]) }
        fake.failUpdates = false
        try store.reconcileAccessibility(catalog: catalog, policies: [:])
        #expect(try store.storedKeys().values.allSatisfy { $0 == .whenUnlockedThisDeviceOnly })
    }
    #endif
}

/// Finding 3: the pipe holds a producer back while its reader is behind.
@Suite struct EventPipeTests {
    final class Count: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        func add() { lock.lock(); value += 1; lock.unlock() }
        var current: Int { lock.lock(); defer { lock.unlock() }; return value }
    }

    @Test func theProducerWaitsForTheReader() async throws {
        let sent = Count()
        let stream = EventPipe<ModelEvent>.stream(limit: 1_000, size: { $0.retainedBytes }) { pipe in
            for _ in 0..<1_000 {
                try await pipe.send(.text(String(repeating: "x", count: 84)))
                sent.add()
            }
        }
        var iterator = stream.makeAsyncIterator()
        _ = try await iterator.next()
        try await Task.sleep(nanoseconds: 100_000_000)
        // 100 bytes an event against a 1,000 byte limit: about ten sent ahead of the reader.
        #expect(sent.current <= 12, "sent \(sent.current)")
        var received = 1
        while try await iterator.next() != nil { received += 1 }
        #expect(received == 1_000)
        #expect(sent.current == 1_000)
    }

    @Test func aFailureReachesTheReaderAfterTheQueuedEvents() async throws {
        let stream = EventPipe<ModelEvent>.stream(limit: 1 << 20, size: { $0.retainedBytes }) { pipe in
            try await pipe.send(.text("a"))
            try await pipe.send(.text("b"))
            throw ModelError.responseTooLarge
        }
        var events: [ModelEvent] = []
        var failure: Error?
        do { for try await event in stream { events.append(event) } } catch { failure = error }
        #expect(events == [.text("a"), .text("b")])
        #expect(failure as? ModelError == .responseTooLarge)
    }

    /// A reader that stops and drops the stream cancels a producer that is waiting.
    @Test func droppingTheStreamCancelsTheProducer() async throws {
        let cancelled = Count()
        do {
            let stream = EventPipe<ModelEvent>.stream(limit: 10, size: { $0.retainedBytes }) { pipe in
                do {
                    while true { try await pipe.send(.text(String(repeating: "y", count: 64))) }
                } catch {
                    if error is CancellationError { cancelled.add() }
                    throw error
                }
            }
            var iterator = stream.makeAsyncIterator()
            _ = try await iterator.next()
        }
        for _ in 0..<2_000 where cancelled.current == 0 { try await Task.sleep(nanoseconds: 10_000_000) }
        #expect(cancelled.current == 1)
    }

    @Test func cancellingTheReaderCancelsTheProducer() async throws {
        let cancelled = Count()
        let stream = EventPipe<ModelEvent>.stream(limit: 10, size: { $0.retainedBytes }) { pipe in
            try await pipe.send(.text("first"))
            do {
                try await Task.sleep(nanoseconds: 10_000_000_000)
            } catch {
                cancelled.add()
                throw error
            }
        }
        let reader = Task {
            var count = 0
            for try await _ in stream { count += 1 }
            return count
        }
        try await Task.sleep(nanoseconds: 50_000_000)
        reader.cancel()
        _ = try? await reader.value
        for _ in 0..<2_000 where cancelled.current == 0 { try await Task.sleep(nanoseconds: 10_000_000) }
        #expect(cancelled.current == 1)
    }
}

/// Finding 3: tool calls past their cap fail with the error made for it.
@Test func toolCallsPastTheCapAreTooLarge() throws {
    var decoder = OpenAIStreamDecoder()
    let piece = String(repeating: "a", count: 64 << 10)
    let event = ServerSentEvent(data: #"{"choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"id":"c","function":{"name":"f","arguments":"\#(piece)"}}]}}]}"#)
    #expect(throws: ModelError.responseTooLarge) {
        for _ in 0..<((WireLimits.maximumToolCallBytes >> 16) + 1) { _ = try decoder.decode(event) }
    }
    #expect(AILog.ErrorKind(ModelError.responseTooLarge) == .responseTooLarge)
}
