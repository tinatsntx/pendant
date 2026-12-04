import Foundation
import Testing
@testable import PendantModels

/// Finding 6: an event's data lines together are bounded, however many lines it has.
@Suite struct EventSizeTests {
    @Test func manySmallDataLinesCannotMakeAnUnboundedEvent() throws {
        var parser = ServerSentEventParser()
        let line = Array("data: \(String(repeating: "x", count: 1_023))\n".utf8)
        var thrown: Error?
        do {
            for _ in 0..<((ServerSentEventParser.maximumEventBytes / 1_024) + 2) { _ = try parser.feed(line) }
        } catch {
            thrown = error
        }
        #expect(thrown as? ServerSentEventParser.ParseError == .eventTooLarge)
    }

    @Test func eventsJustUnderTheLimitStillParse() throws {
        var parser = ServerSentEventParser()
        let lines = 1_000
        let value = String(repeating: "y", count: 99)
        var events: [ServerSentEvent] = []
        for _ in 0..<lines { events += try parser.feed(Array("data: \(value)\n".utf8)) }
        events += try parser.feed(Array("\n".utf8))
        #expect(events.count == 1)
        #expect(events.first?.data.utf8.count == lines * 99 + (lines - 1))
        // The count starts again for the next event.
        for _ in 0..<lines { _ = try parser.feed(Array("data: \(value)\n".utf8)) }
        #expect(try parser.feed(Array("\n".utf8)).count == 1)
    }
}

/// Finding 11: "this month" counts every request of the month, not only the entries kept.
@Suite struct ActivityMonthTotalTests {
    private func entry(_ time: Date, cost: Double) -> ActivityEntry {
        ActivityEntry(time: time, provider: "p", host: "api.example.invalid", model: "m", feature: "ask", purpose: .feature,
                      locality: .cloud, background: false, attempt: 1, passageCount: 0, costUSD: cost, outcome: .completed(.complete))
    }

    @Test func theMonthTotalOutlivesTheTrimmedEntries() async throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "UTC"))
        let storage = InMemoryUsageStorage()
        let log = ActivityLog(storage: storage, calendar: calendar)
        let lastMonth = Date(timeIntervalSince1970: 1_761_955_200)   // 2025-11-01
        let thisMonth = Date(timeIntervalSince1970: 1_764_547_200)   // 2025-12-01
        for _ in 0..<5 { await log.record(entry(lastMonth, cost: 1)) }
        for index in 0..<(ActivityLog.limit + 200) { await log.record(entry(thisMonth.addingTimeInterval(Double(index)), cost: 0.01)) }
        #expect(await log.entries().count == ActivityLog.limit)
        let total = await log.summary(monthOf: thisMonth.addingTimeInterval(86_400))
        #expect(total.requests == ActivityLog.limit + 200)
        let expectedCost: Double = Double(ActivityLog.limit + 200) * 0.01
        #expect(abs(total.costUSD - expectedCost) < 1e-9)
        #expect(await log.summary(monthOf: lastMonth).requests == 5)
        // The totals are saved with the log.
        let reloaded = ActivityLog(storage: storage, calendar: calendar)
        #expect(await reloaded.summary(monthOf: thisMonth).requests == ActivityLog.limit + 200)
    }
}

/// Finding 7: only providers a background-enabled feature routes to need keys readable after the
/// first unlock.
@Suite struct BackgroundKeyClassTests {
    @Test func onlyRoutedProvidersAreReclassified() throws {
        let config = """
            { "schema": 1, "providers": [
              { "id": "apple", "kind": "apple-foundation-models", "name": "Apple", "models": [{ "id": "system", "context": 4096 }] },
              { "id": "cloud", "kind": "anthropic-messages", "name": "Cloud", "baseURL": "https://api.example.invalid", "auth": "x-api-key",
                "models": [{ "id": "big", "context": 200000, "price": { "in": 2, "out": 10 } }] },
              { "id": "other", "kind": "openai-chat-completions", "name": "Other", "baseURL": "https://other.example.invalid/v1",
                "auth": "bearer", "models": [{ "id": "m", "context": 100000, "price": { "in": 1, "out": 1 } }] },
              { "id": "mac", "kind": "openai-chat-completions", "name": "Mac", "baseURL": "http://studio.local:11434/v1",
                "auth": "bearer", "price": { "in": 0, "out": 0 }, "models": [{ "id": "llama", "context": 32000 }] } ],
              "routes": { "ask": ["cloud/big", "mac/llama", "apple/system"], "suggestions": ["other/m", "apple/system"] } }
            """
        let catalog = try ModelCatalog.resolve(defaults: Data(config.utf8), user: nil)
        // Nothing in the background: every key is unlocked-only.
        let foreground: [Feature: FeaturePolicy] = [.ask: FeaturePolicy(allowHomeNetwork: true, allowCloud: true),
                                                    .suggestions: FeaturePolicy(allowCloud: true)]
        #expect(catalog.providersUsedInBackground(policies: foreground).isEmpty)
        // Ask in the background, cloud allowed: only Ask's off-phone providers.
        var askBackground = foreground
        askBackground[.ask]?.allowOffDeviceInBackground = true
        #expect(catalog.providersUsedInBackground(policies: askBackground) == ["cloud", "mac"])
        #expect(catalog.keyAccessibility(for: "cloud", policies: askBackground) == .afterFirstUnlockThisDeviceOnly)
        #expect(catalog.keyAccessibility(for: "other", policies: askBackground) == .whenUnlockedThisDeviceOnly)
        // Background allowed for the home network only: the cloud key stays unlocked-only.
        let homeOnly: [Feature: FeaturePolicy] = [.ask: FeaturePolicy(allowHomeNetwork: true, allowOffDeviceInBackground: true)]
        #expect(catalog.providersUsedInBackground(policies: homeOnly) == ["mac"])
        // Turning background off again returns every key to unlocked-only.
        #expect(catalog.keyAccessibility(for: "cloud", policies: foreground) == .whenUnlockedThisDeviceOnly)
    }

    @Test func reclassifyingFollowsTheSwitches() throws {
        let store = InMemoryCredentialStore()
        let cloud = try #require(KeyOrigin("https://api.example.invalid"))
        let other = try #require(KeyOrigin("https://other.example.invalid"))
        try store.save(try #require(APIKey("sk-synthetic-TEST-0000")), provider: "cloud", origin: cloud, accessibility: .whenUnlockedThisDeviceOnly)
        try store.save(try #require(APIKey("sk-synthetic-TEST-0001")), provider: "other", origin: other, accessibility: .whenUnlockedThisDeviceOnly)
        try store.changeAccessibility(provider: "cloud", origin: cloud, to: .afterFirstUnlockThisDeviceOnly)
        #expect(try store.status(provider: "cloud", origin: cloud) == .saved(accessibility: .afterFirstUnlockThisDeviceOnly))
        #expect(try store.status(provider: "other", origin: other) == .saved(accessibility: .whenUnlockedThisDeviceOnly))
        try store.changeAccessibility(provider: "cloud", origin: cloud, to: .whenUnlockedThisDeviceOnly)
        #expect(try store.status(provider: "cloud", origin: cloud) == .saved(accessibility: .whenUnlockedThisDeviceOnly))
    }
}
