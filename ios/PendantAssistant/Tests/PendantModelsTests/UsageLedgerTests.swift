import Foundation
import Testing
@testable import PendantModels

private let sonnet = ModelPrice(input: 2, output: 10)

@Suite struct UsageLedgerTests {
    @Test func concurrentReservationsCannotOverspend() async throws {
        let ledger = UsageLedger(storage: InMemoryUsageStorage())
        // Each request could cost at most 10,000 in × $2 + 29,000 out × $10 per million = $0.31.
        let worst = UsageLedger.worstCase(price: sonnet, inputTokens: 10_000, maxOutputTokens: 29_000)
        #expect(abs(worst - 0.31) < 1e-12)
        let results = await withTaskGroup(of: Bool.self) { group in
            for _ in 0..<100 {
                group.addTask {
                    (try? await ledger.reserve(provider: "anthropic", locality: .cloud, price: sonnet, budget: 10, overridden: false,
                                               inputTokens: 10_000, maxOutputTokens: 29_000)) != nil
                }
            }
            return await group.reduce(into: [Bool]()) { $0.append($1) }
        }
        // $10 / $0.31 = 32 requests fit; the 33rd would pass the cap.
        #expect(results.filter { $0 }.count == 32)
        #expect(await ledger.spending(provider: "anthropic") <= 10)
        #expect(await ledger.openReservationCount == 32)
    }

    @Test func settlingReplacesTheReservationAndFreesRoom() async throws {
        let ledger = UsageLedger(storage: InMemoryUsageStorage())
        let first = try await ledger.reserve(provider: "p", locality: .cloud, price: sonnet, budget: 1, overridden: false,
                                             inputTokens: 100_000, maxOutputTokens: 50_000)   // worst case $0.70
        await #expect(throws: ModelError.overBudget) {
            _ = try await ledger.reserve(provider: "p", locality: .cloud, price: sonnet, budget: 1, overridden: false,
                                         inputTokens: 100_000, maxOutputTokens: 50_000)
        }
        let cost = await ledger.settle(first, usage: TokenUsage(inputTokens: 10_000, outputTokens: 1_000))
        #expect(abs(cost - 0.03) < 1e-12)
        #expect(abs(await ledger.spending(provider: "p") - 0.03) < 1e-12)
        // Now a second fits.
        _ = try await ledger.reserve(provider: "p", locality: .cloud, price: sonnet, budget: 1, overridden: false,
                                     inputTokens: 100_000, maxOutputTokens: 50_000)
    }

    @Test func releaseKeepsReportedUsageOnly() async throws {
        let ledger = UsageLedger(storage: InMemoryUsageStorage())
        let reservation = try await ledger.reserve(provider: "p", locality: .cloud, price: sonnet, budget: 10, overridden: false,
                                                   inputTokens: 1_000, maxOutputTokens: 1_000)
        #expect(await ledger.release(reservation, reportedUsage: TokenUsage(inputTokens: 1_000, outputTokens: 0)) == 0.002)
        #expect(await ledger.openReservationCount == 0)
        let second = try await ledger.reserve(provider: "p", locality: .cloud, price: sonnet, budget: 10, overridden: false,
                                              inputTokens: 1_000, maxOutputTokens: 1_000)
        #expect(await ledger.release(second, reportedUsage: nil) == 0)
        #expect(await ledger.spending(provider: "p") == 0.002)
    }

    @Test func noUsageReportedKeepsTheWorstCase() async throws {
        let ledger = UsageLedger(storage: InMemoryUsageStorage())
        let reservation = try await ledger.reserve(provider: "p", locality: .cloud, price: sonnet, budget: 10, overridden: false,
                                                   inputTokens: 1_000, maxOutputTokens: 1_000)
        #expect(await ledger.settle(reservation, usage: nil) == reservation.worstCaseUSD)
    }

    @Test func unpricedIsRefusedAndFreeIsNotCounted() async throws {
        let ledger = UsageLedger(storage: InMemoryUsageStorage())
        await #expect(throws: ModelError.blocked(.priceUnknown)) {
            _ = try await ledger.reserve(provider: "p", locality: .cloud, price: nil, budget: nil, overridden: false,
                                         inputTokens: 1, maxOutputTokens: 1)
        }
        await #expect(throws: ModelError.blocked(.priceUnknown)) {
            _ = try await ledger.reserve(provider: "mac", locality: .homeNetwork, price: nil, budget: 10, overridden: false,
                                         inputTokens: 1, maxOutputTokens: 1)
        }
        let free = try await ledger.reserve(provider: "mac", locality: .homeNetwork, price: ModelPrice(input: 0, output: 0), budget: 0,
                                            overridden: false, inputTokens: 1_000_000, maxOutputTokens: 1_000_000)
        #expect(free.worstCaseUSD == 0)
        let device = try await ledger.reserve(provider: "apple", locality: .onDevice, price: nil, budget: 0, overridden: false,
                                              inputTokens: 1, maxOutputTokens: 1)
        #expect(device.worstCaseUSD == 0)
        #expect(await ledger.openReservationCount == 0)
    }

    @Test func theOverrideAndTheTopTier() async throws {
        let ledger = UsageLedger(storage: InMemoryUsageStorage())
        let haiku = ModelPrice(input: 0.10, output: 0.50, tiers: [.init(aboveInputTokens: 100_000, input: 0.50, output: 2.50)])
        // 200,000 input tokens reach the higher tier for the whole request.
        #expect(abs(UsageLedger.worstCase(price: haiku, inputTokens: 200_000, maxOutputTokens: 1_000) - (200_000 * 0.5 + 1_000 * 2.5) / 1e6) < 1e-12)
        _ = try await ledger.reserve(provider: "p", locality: .cloud, price: sonnet, budget: 0, overridden: true,
                                     inputTokens: 1_000, maxOutputTokens: 1_000)
    }

    @Test func reservationsLeftOpenAtExitCountAsSpent() async throws {
        let storage = InMemoryUsageStorage()
        let first = UsageLedger(storage: storage)
        let reservation = try await first.reserve(provider: "p", locality: .cloud, price: sonnet, budget: 10, overridden: false,
                                                  inputTokens: 1_000, maxOutputTokens: 1_000)
        let reopened = UsageLedger(storage: storage)
        #expect(await reopened.openReservationCount == 0)
        #expect(abs(await reopened.spending(provider: "p") - reservation.worstCaseUSD) < 1e-12)
    }

    @Test func spendingIsPerCalendarMonth() async throws {
        let clock = Clock()
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let ledger = UsageLedger(storage: InMemoryUsageStorage(), calendar: calendar, now: { clock.now })
        clock.now = Date(timeIntervalSince1970: 1_764_460_800)   // 2025-11-30 00:00 UTC
        let reservation = try await ledger.reserve(provider: "p", locality: .cloud, price: sonnet, budget: 10, overridden: false,
                                                   inputTokens: 1_000, maxOutputTokens: 1_000)
        await ledger.settle(reservation, usage: TokenUsage(inputTokens: 1_000, outputTokens: 1_000))
        #expect(await ledger.monthKey() == "2025-11")
        clock.now = Date(timeIntervalSince1970: 1_764_547_200)   // 2025-12-01 00:00 UTC
        #expect(await ledger.spending(provider: "p") == 0)
    }

    @Test func anUnreadableLedgerPausesPaidModels() async throws {
        let storage = InMemoryUsageStorage()
        try storage.save(Data("not json".utf8), name: UsageLedger.fileName)
        let ledger = UsageLedger(storage: storage)
        #expect(await ledger.loadProblem != nil)
        await #expect(throws: ModelError.overBudget) {
            _ = try await ledger.reserve(provider: "p", locality: .cloud, price: sonnet, budget: nil, overridden: false,
                                         inputTokens: 1, maxOutputTokens: 1)
        }
        // The bad file is left as it was.
        #expect(try storage.load(UsageLedger.fileName) == Data("not json".utf8))
    }

    @Test func theInputCeilingCountsEveryByte() {
        let request = ModelRequest(model: "m", system: "sys", messages: [.user("héllo")], maxOutputTokens: 10, feature: .ask)
        #expect(UsageLedger.inputTokenCeiling(request) == 3 + 16 + 6 + 1_024)
    }
}

private final class Clock: @unchecked Sendable {
    private let lock = NSLock()
    private var _now = Date()
    var now: Date {
        get { lock.lock(); defer { lock.unlock() }; return _now }
        set { lock.lock(); _now = newValue; lock.unlock() }
    }
}
