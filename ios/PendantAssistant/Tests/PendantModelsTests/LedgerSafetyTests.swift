import Foundation
import Testing
@testable import PendantModels

private let sonnet = ModelPrice(input: 2, output: 10)

/// Storage whose writes can be made to fail, like a full disk.
final class FlakyStorage: UsageStorage, @unchecked Sendable {
    private let lock = NSLock()
    private var files: [String: Data] = [:]
    private var _failing = false
    var failing: Bool {
        get { lock.lock(); defer { lock.unlock() }; return _failing }
        set { lock.lock(); _failing = newValue; lock.unlock() }
    }
    func load(_ name: String) throws -> Data? { lock.lock(); defer { lock.unlock() }; return files[name] }
    func save(_ data: Data, name: String) throws {
        lock.lock(); defer { lock.unlock() }
        if _failing { throw CocoaError(.fileWriteOutOfSpace) }
        files[name] = data
    }
}

/// The review findings on the ledger's safety (PR 18: findings 2, 3 and 10).
@Suite struct LedgerSafetyTests {
    /// Finding 2: a reservation that cannot be saved refuses the request.
    @Test func aReservationThatCannotBeSavedIsRefused() async throws {
        let storage = FlakyStorage()
        let ledger = UsageLedger(storage: storage)
        storage.failing = true
        await #expect(throws: ModelError.blocked(.ledgerNotSaved)) {
            _ = try await ledger.reserve(provider: "p", locality: .cloud, price: sonnet, budget: 10, overridden: false,
                                         inputTokens: 1_000_000, maxOutputTokens: 1)
        }
        #expect(await ledger.openReservationCount == 0)
        #expect(await ledger.spending(provider: "p") == 0)
        // Free and on-device requests write nothing and still run.
        _ = try await ledger.reserve(provider: "mac", locality: .homeNetwork, price: ModelPrice(input: 0, output: 0), budget: 0,
                                     overridden: false, inputTokens: 10, maxOutputTokens: 10)
    }

    /// Finding 2: a settle that cannot be saved keeps the spending, holds paid requests, and is
    /// written by the next save. The file meanwhile still counts the reservation at its worst case.
    @Test func aFailedSettleKeepsTheSpendingAndIsRetried() async throws {
        let storage = FlakyStorage()
        let ledger = UsageLedger(storage: storage)
        let reservation = try await ledger.reserve(provider: "p", locality: .cloud, price: sonnet, budget: 10, overridden: false,
                                                   inputTokens: 100_000, maxOutputTokens: 10_000)   // worst case $0.30
        storage.failing = true
        let cost = await ledger.settle(reservation, usage: TokenUsage(inputTokens: 10_000, outputTokens: 1_000))   // $0.03
        #expect(abs(cost - 0.03) < 1e-12)
        let inMemory = await ledger.spending(provider: "p")
        #expect(abs(inMemory - 0.03) < 1e-12)
        #expect(await ledger.hasUnsavedChanges)
        // Were Keeper to stop now, the next launch would count the worst case: nothing is lost.
        let afterRelaunch = await UsageLedger(storage: storage).spending(provider: "p")
        #expect(abs(afterRelaunch - 0.30) < 1e-12)
        // While the change is unsaved, paid requests wait.
        await #expect(throws: ModelError.blocked(.ledgerNotSaved)) {
            _ = try await ledger.reserve(provider: "p", locality: .cloud, price: sonnet, budget: 10, overridden: false,
                                         inputTokens: 1, maxOutputTokens: 1)
        }
        #expect(!(await ledger.retrySave()))
        storage.failing = false
        #expect(await ledger.retrySave())
        #expect(!(await ledger.hasUnsavedChanges))
        let afterRetry = await UsageLedger(storage: storage).spending(provider: "p")
        #expect(abs(afterRetry - 0.03) < 1e-12)
    }

    /// Finding 2: a failed release is retried by the next reservation, which then succeeds.
    @Test func aFailedReleaseIsWrittenByTheNextReservation() async throws {
        let storage = FlakyStorage()
        let ledger = UsageLedger(storage: storage)
        let reservation = try await ledger.reserve(provider: "p", locality: .cloud, price: sonnet, budget: 10, overridden: false,
                                                   inputTokens: 1_000, maxOutputTokens: 1_000)
        storage.failing = true
        #expect(await ledger.release(reservation, reportedUsage: TokenUsage(inputTokens: 1_000, outputTokens: 0)) == 0.002)
        storage.failing = false
        _ = try await ledger.reserve(provider: "p", locality: .cloud, price: sonnet, budget: 10, overridden: false,
                                     inputTokens: 1_000, maxOutputTokens: 1_000)
        #expect(!(await ledger.hasUnsavedChanges))
        let reloaded = UsageLedger(storage: storage)
        // The release's $0.002 plus the second reservation's worst case, counted as spent on reload.
        let reloadedSpending = await reloaded.spending(provider: "p")
        let expected: Double = 0.002 + 0.012
        #expect(abs(reloadedSpending - expected) < 1e-12)
    }

    /// Finding 10: settling twice counts once, and a release after a settle changes nothing.
    @Test func settleAndReleaseHappenOnce() async throws {
        let ledger = UsageLedger(storage: InMemoryUsageStorage())
        let reservation = try await ledger.reserve(provider: "q", locality: .cloud, price: ModelPrice(input: 1, output: 0), budget: 10,
                                                   overridden: false, inputTokens: 1_000_000, maxOutputTokens: 1)
        #expect(await ledger.settle(reservation, usage: nil) == 1)
        #expect(await ledger.settle(reservation, usage: nil) == 0)
        #expect(await ledger.release(reservation, reportedUsage: TokenUsage(inputTokens: 1_000_000, outputTokens: 0)) == 0)
        #expect(await ledger.spending(provider: "q") == 1)
        let second = try await ledger.reserve(provider: "q", locality: .cloud, price: ModelPrice(input: 1, output: 0), budget: 10,
                                              overridden: false, inputTokens: 1_000_000, maxOutputTokens: 1)
        #expect(await ledger.release(second, reportedUsage: nil) == 0)
        #expect(await ledger.settle(second, usage: nil) == 0)
        #expect(await ledger.spending(provider: "q") == 1)
        #expect(await ledger.openReservationCount == 0)
    }

    /// Finding 10: releasing a zero-dollar reservation of a paid model closes its entry.
    @Test func releasingAZeroDollarReservationClosesIt() async throws {
        let ledger = UsageLedger(storage: InMemoryUsageStorage())
        let reservation = try await ledger.reserve(provider: "z", locality: .cloud, price: ModelPrice(input: 0, output: 10), budget: 0,
                                                   overridden: false, inputTokens: 1_200, maxOutputTokens: 0)
        #expect(reservation.worstCaseUSD == 0)
        #expect(await ledger.openReservationCount == 1)
        _ = await ledger.release(reservation, reportedUsage: nil)
        #expect(await ledger.openReservationCount == 0)
    }

    /// Finding 3: the reservation uses the highest rate any reachable tier charges, so a cheaper tier
    /// at the ceiling cannot authorize a request that settles at the base rate.
    @Test func theReservationUsesTheHighestReachableTier() async throws {
        let falling = ModelPrice(input: 2, output: 10, tiers: [.init(aboveInputTokens: 500, input: 0, output: 0)])
        let fallingWorst = UsageLedger.worstCase(price: falling, inputTokens: 1_200, maxOutputTokens: 64)
        let atBaseRates: Double = (1_200.0 * 2.0 + 64.0 * 10.0) / 1_000_000.0
        #expect(abs(fallingWorst - atBaseRates) < 1e-12)
        let ledger = UsageLedger(storage: InMemoryUsageStorage())
        await #expect(throws: ModelError.overBudget) {
            _ = try await ledger.reserve(provider: "p", locality: .cloud, price: falling, budget: 0, overridden: false,
                                         inputTokens: 1_200, maxOutputTokens: 64)
        }
        // A rising tier the ceiling reaches is charged at its rate; one it does not reach is not.
        let rising = ModelPrice(input: 0.1, output: 0.5, tiers: [.init(aboveInputTokens: 100_000, input: 0.5, output: 2.5)])
        let reached = UsageLedger.worstCase(price: rising, inputTokens: 200_000, maxOutputTokens: 1_000)
        let reachedExpected: Double = (200_000.0 * 0.5 + 1_000.0 * 2.5) / 1_000_000.0
        #expect(abs(reached - reachedExpected) < 1e-12)
        let notReached = UsageLedger.worstCase(price: rising, inputTokens: 50_000, maxOutputTokens: 1_000)
        let notReachedExpected: Double = (50_000.0 * 0.1 + 1_000.0 * 0.5) / 1_000_000.0
        #expect(abs(notReached - notReachedExpected) < 1e-12)
    }
}

/// Finding 3: configs whose tiers get cheaper, or that name an output cap field the format does not
/// honor, are refused at load time.
@Suite struct OutputCapConfigTests {
    private func provider(_ fields: String, kind: String = "openai-chat-completions", price: String = #"{ "in": 2, "out": 10 }"#) -> String {
        """
        { "schema": 1, "providers": [
          { "id": "p", "kind": "\(kind)", "name": "P", "baseURL": "https://api.example.invalid/v1", "auth": "bearer", \(fields)
            "models": [{ "id": "m", "context": 100000, "price": \(price) }] } ] }
        """
    }

    @Test func cheaperTiersAreRefused() throws {
        for price in [#"{ "in": 2, "out": 10, "tiers": [{ "aboveInputTokens": 500, "in": 0, "out": 0 }] }"#,
                      #"{ "in": 2, "out": 10, "tiers": [{ "aboveInputTokens": 500, "in": 3, "out": 9 }] }"#,
                      #"{ "in": 2, "out": 10, "tiers": [{ "aboveInputTokens": 500, "in": 4, "out": 15 }, { "aboveInputTokens": 900, "in": 3, "out": 20 }] }"#] {
            #expect(throws: ConfigError.self, "\(price)") { _ = try catalog(provider("", price: price)) }
            // The owner's file is rejected and the shipped defaults stay.
            let fallback = try catalog(tieredConfig, user: provider("", price: price))
            guard case .rejected = fallback.userLayer else { Issue.record("accepted \(price)"); continue }
        }
        _ = try catalog(provider("", price: #"{ "in": 2, "out": 10, "tiers": [{ "aboveInputTokens": 500, "in": 2, "out": 15 }] }"#))
        // The shipped defaults pass.
        _ = try ModelCatalog.resolveShippedDefaults(user: nil)
    }

    @Test func outputCapFieldsAreChecked() throws {
        #expect(throws: ConfigError.self) { _ = try catalog(provider(#""maxTokensField": "max_output","#)) }
        #expect(throws: ConfigError.self) { _ = try catalog(provider(#""maxTokensField": "MAX_TOKENS","#)) }
        #expect(throws: ConfigError.self) { _ = try catalog(provider(#""maxTokensField": "max_completion_tokens","#, kind: "anthropic-messages")) }
        #expect(try catalog(provider(#""maxTokensField": "max_completion_tokens","#)).provider("p")?.maxTokensField == "max_completion_tokens")
        #expect(try catalog(provider(#""maxTokensField": "max_tokens","#, kind: "anthropic-messages")).provider("p") != nil)
        #expect(try catalog(provider("")).provider("p")?.maxTokensField == nil)
    }

    /// Every model request carries exactly one output cap, in an honored field, equal to what the
    /// ledger reserves (`WireRequest.outputCap`), even for a cap field the loader would refuse.
    @Test func everyRequestSendsTheCapItReserves() throws {
        let request = ModelRequest(model: "m", messages: [.user("synthetic")], maxOutputTokens: 64,
                                   parameters: ["max_tokens": .number(100_000), "max_output_tokens": .number(100_000)], feature: .ask)
        for field in [nil, "max_tokens", "max_completion_tokens", "max_output", "bogus"] {
            let wire = OpenAIChatWire.chatRequest(request, headers: [:], maxTokensField: field)
            let data = try #require(wire.body)
            let body = try #require(JSONValue.parse(data))
            let expected = field == "max_completion_tokens" ? "max_completion_tokens" : "max_tokens"
            #expect(wire.outputCap == 64)
            #expect(body[expected] == .number(64), "\(String(describing: field))")
            let caps = ["max_tokens", "max_completion_tokens", "max_output_tokens", "max_output", "bogus"].filter { body[$0] != nil }
            #expect(caps == [expected], "\(String(describing: field))")
        }
        let anthropic = AnthropicMessagesWire.messagesRequest(request, headers: [:])
        #expect(anthropic.outputCap == 64)
        let anthropicBody = try #require(anthropic.body)
        #expect(JSONValue.parse(anthropicBody)?["max_tokens"] == .number(64))
        // A cap below one is sent and reserved as one.
        var zero = request
        zero.maxOutputTokens = 0
        #expect(OpenAIChatWire.chatRequest(zero, headers: [:], maxTokensField: nil).outputCap == 1)
    }
}
