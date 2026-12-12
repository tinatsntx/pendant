import Foundation
import Testing
@testable import PendantModels
import PendantModelsTesting

// Repros for the third review of PR 18. Each test is the reviewer's probe, kept as a regression test.

/// Finding 1: a key is widened only for providers the router could really use in the background,
/// so the locality ceiling, the feature's switches and its background switch all count.
@Suite struct BackgroundEligibilityTests {
    private let config = """
        { "schema": 1, "providers": [
          { "id": "apple", "kind": "apple-foundation-models", "name": "Apple", "models": [{ "id": "system", "context": 4096 }] },
          { "id": "cloud", "kind": "anthropic-messages", "name": "Cloud", "baseURL": "https://api.example.invalid", "auth": "x-api-key",
            "models": [{ "id": "big", "context": 200000, "price": { "in": 2, "out": 10 } }] },
          { "id": "mac", "kind": "openai-chat-completions", "name": "Mac", "baseURL": "http://studio.local:11434/v1",
            "auth": "bearer", "price": { "in": 0, "out": 0 }, "models": [{ "id": "llama", "context": 32000 }] } ],
          "routes": { "ask": ["cloud/big", "apple/system"] } }
        """
    private let everything: [Feature: FeaturePolicy] = [
        .ask: FeaturePolicy(allowHomeNetwork: true, allowCloud: true, allowOffDeviceInBackground: true),
        .suggestions: FeaturePolicy(allowHomeNetwork: true, allowCloud: true, allowOffDeviceInBackground: true)]

    private func catalog(routes: String) throws -> ModelCatalog {
        try ModelCatalog.resolve(defaults: Data(config.utf8), user: Data(#"{ "schema": 1, "routes": \#(routes) }"#.utf8))
    }

    /// The reviewer's route: on device first, so the router never reaches the cloud entry.
    @Test func aCloudEntryAfterTheOnDeviceModelIsNeverWidened() throws {
        let catalog = try catalog(routes: #"{ "ask": ["apple/system", "cloud/big"] }"#)
        #expect(catalog.providersUsedInBackground(policies: everything).isEmpty)
        #expect(catalog.keyAccessibility(for: "cloud", policies: everything) == .whenUnlockedThisDeviceOnly)
    }

    @Test func theCeilingHoldsAfterTheMac() throws {
        let catalog = try catalog(routes: #"{ "ask": ["mac/llama", "cloud/big", "apple/system"] }"#)
        #expect(catalog.providersUsedInBackground(policies: everything) == ["mac"])
    }

    /// A Mac entry the feature's switches refuse still holds the route at the home network.
    @Test func aRefusedEntryStillLowersTheCeiling() throws {
        let catalog = try catalog(routes: #"{ "ask": ["mac/llama", "cloud/big"] }"#)
        let cloudOnly: [Feature: FeaturePolicy] = [.ask: FeaturePolicy(allowCloud: true, allowOffDeviceInBackground: true)]
        #expect(catalog.providersUsedInBackground(policies: cloudOnly).isEmpty)
    }

    /// A provider the catalog does not know holds the route on the phone, as in the router.
    @Test func anUnknownProviderHoldsTheRouteOnThePhone() throws {
        let catalog = try catalog(routes: #"{ "ask": ["cloud/big"] }"#)
        var edited = catalog
        edited.routes[.ask] = [ModelRef("gone/model")!, ModelRef("cloud/big")!]
        #expect(edited.providersUsedInBackground(policies: everything).isEmpty)
    }

    /// A model the catalog does not list, or a provider this build has no adapter for, is never used.
    @Test func unusableEntriesAreNotWidened() throws {
        // Config refuses such a route, but a live list can drop a model a route names.
        var missingModel = try catalog(routes: #"{ "ask": ["cloud/big", "apple/system"] }"#)
        missingModel.routes[.ask] = [ModelRef("cloud/missing")!, ModelRef("apple/system")!]
        #expect(missingModel.providersUsedInBackground(policies: everything).isEmpty)
        let routed = try catalog(routes: #"{ "ask": ["cloud/big", "mac/llama", "apple/system"] }"#)
        #expect(routed.providersUsedInBackground(policies: everything) == ["cloud", "mac"])
        // A build without networking has only the on-device adapter.
        let onDeviceOnly = ModelRegistry(catalog: routed)
        #expect(onDeviceOnly.providersUsedInBackground(policies: everything).isEmpty)
        #expect(onDeviceOnly.keyAccessibility(for: "cloud", policies: everything) == .whenUnlockedThisDeviceOnly)
        #expect(ModelRegistry(catalog: routed, factories: scriptedFactories()).providersUsedInBackground(policies: everything) == ["cloud", "mac"])
    }

    /// The widening rule matches what the router decides for a background request, on every route.
    @Test func wideningMatchesTheRouterForEveryRoute() async throws {
        let entries = ["apple/system", "cloud/big", "mac/llama"]
        var routes: [[String]] = [[]]
        for _ in 0..<3 { routes = routes.flatMap { route in entries.filter { !route.contains($0) }.map { route + [$0] } + [route] } }
        let policies: [[Feature: FeaturePolicy]] = [
            everything,
            [.ask: FeaturePolicy(allowCloud: true, allowOffDeviceInBackground: true)],
            [.ask: FeaturePolicy(allowHomeNetwork: true, allowOffDeviceInBackground: true)],
            [.ask: FeaturePolicy(allowHomeNetwork: true, allowCloud: true)],
        ]
        for route in Set(routes.map { $0.joined(separator: ",") }) where !route.isEmpty {
            let list = route.split(separator: ",").map { "\"\($0)\"" }.joined(separator: ", ")
            let catalog = try catalog(routes: #"{ "ask": [\#(list)] }"#)
            for policy in policies {
                let state = RoutingState(policies: policy, savedCredentials: ["cloud", "mac"])
                let decision = await ModelRouter(registry: ModelRegistry(catalog: catalog, factories: scriptedFactories()), state: state)
                    .decide(RoutingContext(feature: .ask, background: true))
                let routed = Set(decision.candidates.filter { $0.locality.leavesPhone }.map(\.provider.id))
                #expect(catalog.providersUsedInBackground(policies: policy) == routed, "\(route) \(policy)")
            }
        }
    }
}

/// Finding 4: the origin label keeps the trailing dot Foundation sends, and one IPv6 address has one label.
@Suite struct OriginLabelTests {
    @Test func aTrailingDotIsAnotherDestination() throws {
        let plain = try #require(KeyOrigin("https://printer"))
        let dotted = try #require(KeyOrigin("https://printer."))
        #expect(plain != dotted)
        #expect(dotted.description == "https://printer.:443")
        #expect(KeyOrigin(dotted.description) == dotted)
        // The label names the host Foundation will connect to.
        let url = try #require(URL(string: "https://printer./v1/messages"))
        #expect(KeyOrigin(url: url) == dotted)
        #expect(KeyOrigin(url: url)?.host == url.host)
        #expect(try #require(KeyOrigin("https://BÜCHER.example.:443")).host == "xn--bcher-kva.example.")
        #expect(KeyOrigin("https://BÜCHER.example.:443") != KeyOrigin("https://xn--bcher-kva.example"))
        #expect(KeyOrigin("https://printer..") == nil)
    }

    @Test func equivalentIPv6FormsShareOneLabel() throws {
        let forms = ["http://[::1]", "http://[0:0:0:0:0:0:0:1]", "http://[0000::0001]", "http://[::0:1]", "http://[0::0:0:1]:80"]
        let labels = Set(try forms.map { try #require(KeyOrigin($0), "\($0)").description })
        #expect(labels == ["http://[::1]:80"])
        #expect(KeyOrigin("https://[2001:DB8:0:0:1:0:0:1]")?.description == "https://[2001:db8::1:0:0:1]:443")
        #expect(KeyOrigin("https://[2001:db8:0:0:1::1]") == KeyOrigin("https://[2001:db8::1:0:0:1]"))
        #expect(KeyOrigin("https://[::ffff:192.0.2.1]") == KeyOrigin("https://[::ffff:c000:201]"))
        // The longest zero run is compressed, the first one on a tie (RFC 5952 §4.2.3).
        #expect(KeyOrigin("https://[fe80:0:0:0:1:0:0:0]")?.description == "https://[fe80::1:0:0:0]:443")
        #expect(KeyOrigin("https://[fe80:0:0:1:0:0:0:1]")?.description == "https://[fe80:0:0:1::1]:443")
        #expect(KeyOrigin("https://[1:0:2:3:4:5:6:7]")?.description == "https://[1:0:2:3:4:5:6:7]:443")
        #expect(KeyOrigin.normalize(host: "[FE80::1%en0]") == "fe80::1%en0")
        #if canImport(Darwin)
        // A zone is kept, and its text parses back to the same origin. (Linux Foundation 6.0 parses
        // zoned URLs differently, so the URL round trip is checked on Apple platforms.)
        let zonedURL = try #require(URL(string: "http://[fe80::1%25en0]:8080"))
        let zoned = try #require(KeyOrigin(url: zonedURL))
        #expect(zoned.host == "fe80::1%en0")
        #expect(KeyOrigin(zoned.description) == zoned)
        #endif
        // Different addresses stay apart, and a malformed literal is no origin.
        #expect(KeyOrigin("http://[::1]") != KeyOrigin("http://[::2]"))
        #expect(KeyOrigin.normalize(host: "[1::2::3]") == nil)
        #expect(KeyOrigin.normalize(host: "[12345::1]") == nil)
        #expect(KeyOrigin.normalize(host: "[1:2:3:4:5:6:7:8:9]") == nil)
        #expect(KeyOrigin.normalize(host: "[::g]") == nil)
    }
}

/// Finding 5: the ledger recovers in process once its file can be read again, and an encoding
/// failure is a write failure, not an empty successful save.
@Suite struct LedgerRecoveryTests {
    final class FlakyStorage: UsageStorage, @unchecked Sendable {
        private let lock = NSLock()
        private var _data: Data?
        private var _failRead = false
        var failRead: Bool {
            get { lock.lock(); defer { lock.unlock() }; return _failRead }
            set { lock.lock(); _failRead = newValue; lock.unlock() }
        }
        var data: Data? { lock.lock(); defer { lock.unlock() }; return _data }
        func load(_ name: String) throws -> Data? {
            lock.lock(); defer { lock.unlock() }
            if _failRead { throw CocoaError(.fileReadNoPermission) }
            return _data
        }
        func save(_ data: Data, name: String) throws { lock.lock(); _data = data; lock.unlock() }
    }

    private func reserve(_ ledger: UsageLedger, price: ModelPrice = ModelPrice(input: 1, output: 0), budget: Double? = 10,
                         inputTokens: Int = 1_000_000) async throws -> UsageLedger.Reservation {
        try await ledger.reserve(provider: "fixture", locality: .cloud, price: price, budget: budget, overridden: false,
                                 inputTokens: inputTokens, maxOutputTokens: 1)
    }

    @Test func aTransientReadFailureRecoversInProcess() async throws {
        let storage = FlakyStorage()
        let seed = UsageLedger(storage: storage)
        let earlier = try await reserve(seed)
        _ = await seed.settle(earlier, usage: TokenUsage(inputTokens: 100_000, outputTokens: 0))
        #expect(await seed.spending(provider: "fixture") == 0.1)

        storage.failRead = true
        let ledger = UsageLedger(storage: storage)
        #expect(await ledger.loadProblem != nil)
        await #expect(throws: ModelError.overBudget) { _ = try await reserve(ledger) }
        // Still unreadable: nothing is written over the file and paid requests stay paused.
        #expect(await ledger.retrySave() == false)
        #expect(await ledger.loadProblem != nil)

        storage.failRead = false
        #expect(await ledger.retrySave())
        #expect(await ledger.loadProblem == nil)
        // The spending already on disk is kept, and a paid request is allowed again.
        #expect(await ledger.spending(provider: "fixture") == 0.1)
        let next = try await reserve(ledger)
        #expect(await ledger.openReservationCount == 1)
        _ = await ledger.release(next, reportedUsage: nil)
    }

    /// The next paid reservation tries the file again by itself, without a call to `retrySave`.
    @Test func aReservationRetriesTheFile() async throws {
        let storage = FlakyStorage()
        storage.failRead = true
        let ledger = UsageLedger(storage: storage)
        storage.failRead = false
        let reservation = try await reserve(ledger)
        #expect(await ledger.loadProblem == nil)
        #expect(await ledger.openReservationCount == 1)
        _ = await ledger.release(reservation, reportedUsage: nil)
    }

    /// Reservations an earlier run left open still count at their worst case after recovery.
    @Test func recoveryCountsReservationsLeftOpen() async throws {
        let storage = FlakyStorage()
        let crashed = UsageLedger(storage: storage)
        _ = try await reserve(crashed)   // 1 dollar worst case, never settled
        storage.failRead = true
        let ledger = UsageLedger(storage: storage)
        storage.failRead = false
        #expect(await ledger.retrySave())
        #expect(await ledger.spending(provider: "fixture") == 1)
        #expect(await ledger.openReservationCount == 0)
    }

    /// A value JSON cannot hold (here an infinite worst case) is a failed write: the reservation is
    /// refused and the file keeps its earlier contents, rather than being replaced by nothing.
    @Test func anEncodingFailureIsAWriteFailure() async throws {
        let storage = FlakyStorage()
        let ledger = UsageLedger(storage: storage)
        let before = try #require(storage.data)
        #expect(!before.isEmpty)
        await #expect(throws: ModelError.blocked(.ledgerNotSaved)) {
            _ = try await reserve(ledger, price: ModelPrice(input: 1e308, output: 0), budget: nil)
        }
        #expect(storage.data == before)
        #expect(await ledger.openReservationCount == 0)

        // A settle whose cost cannot be encoded stays unsaved, and the next reservation is refused.
        let open = try await reserve(ledger, price: ModelPrice(input: 1e300, output: 0), budget: nil, inputTokens: 1)
        let saved = try #require(storage.data)
        _ = await ledger.settle(open, usage: TokenUsage(inputTokens: 1_000_000_000, outputTokens: 0))
        #expect(await ledger.hasUnsavedChanges)
        #expect(storage.data == saved)
        #expect(await ledger.retrySave() == false)
        await #expect(throws: ModelError.blocked(.ledgerNotSaved)) { _ = try await reserve(ledger, budget: nil) }
    }
}

/// Finding 3: tool-call arguments cannot grow without bound across events. Forty 64 KiB pieces
/// (2.5 MiB) are well past the 1 MiB cap, and each event alone is far below the parser's limit.
@Suite struct ToolArgumentBoundTests {
    private func chunk(_ arguments: String, index: Int = 0) -> ServerSentEvent {
        let escaped = arguments.replacingOccurrences(of: "\"", with: "\\\"")
        return ServerSentEvent(data: #"{"choices":[{"index":0,"delta":{"tool_calls":[{"index":\#(index),"id":"call_1","function":{"name":"lookup","arguments":"\#(escaped)"}}]}}]}"#)
    }

    @Test func openAIArgumentsAreCapped() throws {
        var decoder = OpenAIStreamDecoder()
        let piece = String(repeating: "a", count: 64 << 10)
        #expect(throws: ModelError.self) {
            for _ in 0..<(40) { _ = try decoder.decode(chunk(piece)) }
        }
    }

    @Test func openAIArgumentsAcrossManyCallsAreCapped() throws {
        var decoder = OpenAIStreamDecoder()
        let piece = String(repeating: "a", count: 64 << 10)
        #expect(throws: ModelError.self) {
            for index in 0..<(40) { _ = try decoder.decode(chunk(piece, index: index)) }
        }
    }

    @Test func anthropicArgumentsAreCapped() throws {
        var decoder = AnthropicStreamDecoder()
        _ = try decoder.decode(ServerSentEvent(event: "content_block_start", data: #"{"type":"content_block_start","index":0,"content_block":{"type":"tool_use","id":"t1","name":"lookup","input":{}}}"#))
        let piece = String(repeating: "a", count: 64 << 10)
        let delta = ServerSentEvent(event: "content_block_delta", data: #"{"type":"content_block_delta","index":0,"delta":{"type":"input_json_delta","partial_json":"\#(piece)"}}"#)
        #expect(throws: ModelError.self) {
            for _ in 0..<(40) { _ = try decoder.decode(delta) }
        }
    }

    /// Ordinary tool calls well under the cap still decode.
    @Test func smallToolCallsDecode() throws {
        var decoder = OpenAIStreamDecoder()
        _ = try decoder.decode(chunk(#"{"q":"#))
        _ = try decoder.decode(chunk(#""kite"}"#))
        let events = try decoder.decode(ServerSentEvent(data: #"{"choices":[{"index":0,"delta":{},"finish_reason":"tool_calls"}]}"#))
        #expect(events == [.toolCall(id: "call_1", name: "lookuplookup", argumentsJSON: #"{"q":"kite"}"#)])
    }
}

/// Finding 3: the router pulls from its model only as fast as its own reader takes events, so
/// decoded events cannot pile up between the adapter and the screen.
@Suite struct RouterBackpressureTests {
    /// An adapter that makes events only when asked, and counts how many it was asked for.
    struct CountingProvider: ModelProvider {
        let spec: ProviderSpec
        let pulled: Counter
        var descriptor: ProviderDescriptor { spec.descriptor }
        func models() async throws -> [ModelDescriptor] { [] }
        func availability() async -> ProviderAvailability { .available }
        func send(_ request: ModelRequest) -> AsyncThrowingStream<ModelEvent, Error> {
            let pulled = pulled
            let text = String(repeating: "x", count: 16 << 10)
            return AsyncThrowingStream(unfolding: {
                let count = pulled.increment()
                return count <= 10_000 ? .text(text) : nil
            })
        }
    }

    final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        func increment() -> Int { lock.lock(); defer { lock.unlock() }; value += 1; return value }
        var count: Int { lock.lock(); defer { lock.unlock() }; return value }
    }

    @Test func aSlowReaderHoldsTheModelBack() async throws {
        let catalog = try catalog(#"""
            { "schema": 1, "providers": [
              { "id": "apple", "kind": "apple-foundation-models", "name": "Apple", "models": [{ "id": "system", "context": 4096 }] } ],
              "routes": { "ask": ["apple/system"] } }
            """#)
        let pulled = Counter()
        let registry = ModelRegistry(catalog: catalog, factories: [ProviderKind.appleFoundationModels: { CountingProvider(spec: $0, pulled: pulled) }])
        let stream = ModelRouter(registry: registry, state: RoutingState()).stream(syntheticRequest, context: RoutingContext(feature: .ask))
        var iterator = stream.makeAsyncIterator()
        _ = try await iterator.next()
        _ = try await iterator.next()
        try await Task.sleep(nanoseconds: 300_000_000)
        // 10,000 events of 16 KiB were on offer; only a small window ahead of the reader was made.
        #expect(pulled.count < 100, "pulled \(pulled.count)")
    }
}

/// Finding 6: the model layer reads its bundled file with a file API that cannot load a URL from
/// the network, and the source scan refuses Foundation's general URL loaders there.
@Test func theModelLayerUsesNoURLLoaders() throws {
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let loader = try NSRegularExpression(pattern: urlLoaderPattern)
    let folders = ["Sources/PendantModels", "Sources/PendantModelsTesting", "Sources/PendantAssistant", "Sources/PendantHistory"]
    var checked = 0
    for folder in folders {
        let enumerator = try #require(FileManager.default.enumerator(at: root.appending(path: folder), includingPropertiesForKeys: nil))
        for case let file as URL in enumerator where file.pathExtension == "swift" && !file.path.contains("/Transport/") {
            let text = String(decoding: try #require(FileManager.default.contents(atPath: file.path)), as: UTF8.self)
            checked += 1
            #expect(loader.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) == nil, "\(file.lastPathComponent) uses a URL loader")
        }
    }
    #expect(checked > 10)
    for sample in ["Data(contentsOf: url)", "try String(contentsOf: u, encoding: .utf8)", "NSData(contentsOf: u)",
                   "NSDictionary(contentsOf: u)", "XMLParser(contentsOf: u)", "InputStream(url: u)", "NSString(contentsOf: u, encoding: 4)"] {
        #expect(loader.firstMatch(in: sample, range: NSRange(sample.startIndex..., in: sample)) != nil, "\(sample)")
    }
    for sample in ["data.append(contentsOf: bytes)", "handle.write(contentsOf: data)", "FileManager.default.contents(atPath: path)"] {
        #expect(loader.firstMatch(in: sample, range: NSRange(sample.startIndex..., in: sample)) == nil, "\(sample)")
    }
}

/// Foundation initializers that load whatever URL they are given, http included.
let urlLoaderPattern = #"\b(?:Data|NSData|String|NSString|NSAttributedString|AttributedString|NSDictionary|NSArray|XMLParser|PropertyListSerialization)\s*\(\s*contentsOf\s*:|\b(?:InputStream|NSInputStream)\s*\(\s*url\s*:|\bcontentsOfURL\b"#
