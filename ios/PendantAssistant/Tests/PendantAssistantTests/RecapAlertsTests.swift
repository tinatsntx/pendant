import Foundation
@testable import PendantAssistant
import PendantModels
import Testing

// Phase 4b-2: the owner's opt-in recap alert, on Linux. Off, not allowed by iOS or not yet asked, nothing is announced
// and everything waiting is cleared; turned on, only entries a charging run wrote since then and recently are
// announced, once, in one alert whose text is counts only and whose tap opens the entry (or the history for several);
// an alert iOS refused is tried again with the same identifier, and one added but not yet cleared in the store is never
// announced twice. Synthetic data only.

private let alertNow = recapDate("2026-12-02 07:30")
private let alertsOn = RecapAlertSettings.on(at: recapDate("2026-12-01 20:00"))

private func candidate(_ id: String, _ kind: RecapKind = .recap, at time: String = "2026-12-02 07:05") -> RecapAlertCandidate {
    RecapAlertCandidate(entryID: id, kind: kind, created: recapDate(time))
}

private func alertEntry(_ id: String, kind: RecapKind, created: String, notify: Bool) -> RecapEntry {
    let date = recapDate(created)
    return RecapEntry(id: id, scheduleID: "s-" + id, occurrence: "2026-12-02", kind: kind,
                      title: kind == .recap ? "Morning recap" : "Secret project name", prompt: kind == .recap ? "" : "Who said what?",
                      coveredDay: "2026-12-01", due: date, created: date, updated: date, trigger: notify ? .wake : .open,
                      state: .nothingToRecap, writer: "apple/system#recap-1", fingerprint: "fp", notifyPending: notify, body: RecapBody())
}

@Test func alertsAreOffUntilTheOwnerTurnsThemOnAndIOSAllowsThem() {
    let pending = [candidate("A"), candidate("B", .prompt)]
    let cases: [(RecapAlertSettings, RecapAlertPermission)] = [(.off, .allowed), (alertsOn, .denied), (alertsOn, .notAsked),
                                                                (RecapAlertSettings(enabled: true, since: nil), .allowed)]
    for (settings, permission) in cases {
        let plan = RecapAlertPlan.make(pending: pending, settings: settings, permission: permission, delivered: [], now: alertNow)
        #expect(plan.announce.isEmpty)
        #expect(plan.retire == ["A", "B"])
        #expect(plan.body == nil && plan.route == nil && plan.identifier == nil)
    }
    #expect(RecapAlertSettings.off == RecapAlertSettings())
    #expect(!RecapAlertSwitch.isOn(.off, permission: .allowed))
    #expect(!RecapAlertSwitch.isOn(alertsOn, permission: .denied))
    #expect(!RecapAlertSwitch.isOn(alertsOn, permission: nil))
    #expect(RecapAlertSwitch.isOn(alertsOn, permission: .allowed))
    // Permission is asked for only from the owner's own tap, and a denial is said, not asked again.
    #expect(RecapAlertSwitch.turningOn(with: .notAsked) == .ask)
    #expect(RecapAlertSwitch.turningOn(with: .denied) == .denied)
    #expect(RecapAlertSwitch.turningOn(with: .allowed) == .on)
}

@Test func turningAlertsOnNeverBackfillsOrAnnouncesSomethingOld() {
    let before = candidate("old", at: "2026-12-01 19:59")
    let stale = candidate("stale", at: "2026-12-01 19:00")
    let fresh = candidate("fresh", at: "2026-12-02 07:05")
    let plan = RecapAlertPlan.make(pending: [before, fresh, stale], settings: alertsOn, permission: .allowed, delivered: [], now: alertNow)
    #expect(plan.announce == [fresh])
    #expect(plan.retire == ["old", "stale"])
    // Written since alerts were turned on, but longer ago than the limit: an old alert would only confuse.
    let late = RecapAlertPlan.make(pending: [fresh], settings: alertsOn, permission: .allowed, delivered: [],
                                   now: fresh.created.addingTimeInterval(RecapAlertPlan.maximumAge + 1))
    #expect(late.announce.isEmpty && late.retire == ["fresh"])
}

@Test func oneAlertSaysCountsOnlyAndOpensItsEntryOrTheHistory() {
    let one = RecapAlertPlan.make(pending: [candidate("E-1")], settings: alertsOn, permission: .allowed, delivered: [], now: alertNow)
    #expect(one.body == "Your morning recap is ready.")
    #expect(one.route == .entry("E-1"))
    let two = RecapAlertPlan.make(pending: [candidate("E-2", .prompt, at: "2026-12-02 07:06"), candidate("E-1"),
                                            candidate("E-3", .prompt, at: "2026-12-02 07:07")],
                                  settings: alertsOn, permission: .allowed, delivered: [], now: alertNow)
    #expect(two.announce.map(\.entryID) == ["E-1", "E-2", "E-3"])
    #expect(two.body == "Your morning recap and 2 scheduled prompts are ready.")
    #expect(two.route == .history)
    #expect(two.retire.isEmpty)
    // The same entry listed twice is announced once.
    let doubled = RecapAlertPlan.make(pending: [candidate("E-1"), candidate("E-1")], settings: alertsOn, permission: .allowed,
                                      delivered: [], now: alertNow)
    #expect(doubled.announce.count == 1)
}

@Test func anAlertsIdentifierIsStableOpaqueAndItsOwn() throws {
    let a = RecapAlertPlan.make(pending: [candidate("E-1"), candidate("E-2", .prompt)], settings: alertsOn, permission: .allowed,
                                delivered: [], now: alertNow)
    let b = RecapAlertPlan.make(pending: [candidate("E-2", .prompt), candidate("E-1")], settings: alertsOn, permission: .allowed,
                                delivered: [], now: alertNow)
    let c = RecapAlertPlan.make(pending: [candidate("E-1")], settings: alertsOn, permission: .allowed, delivered: [], now: alertNow)
    let id = try #require(a.identifier)
    #expect(id == b.identifier)
    #expect(id != c.identifier)
    #expect(id.hasPrefix(RecapAlertPlan.identifierPrefix))
    #expect(!id.contains("E-1") && !id.contains("E-2"))
    #expect(id.count == RecapAlertPlan.identifierPrefix.count + 16)
    // FNV-1a 64 of the empty string, so the digest is the same on every platform and launch.
    #expect(RecapAlertPlan.digest("") == "cbf29ce484222325")
    // The 9 pm summary and the reminder to reopen Keeper have identifiers of their own.
    #expect(!"keeper.daily-summary".hasPrefix(RecapAlertPlan.identifierPrefix))
    #expect(!"keeper.reopen-reminder".hasPrefix(RecapAlertPlan.identifierPrefix))
}

@Test func theLedgerIsBoundedAndForgetsWhatTheStoreCleared() {
    var ledger = RecapAlertLedger()
    ledger.record(["A", "B"])
    ledger.record(["B", "C"])
    #expect(ledger.delivered == ["A", "B", "C"])
    ledger.forget(["A", "C", "Z"])
    #expect(ledger.ids == ["B"])
    ledger.record((0..<(RecapAlertLedger.limit + 10)).map { "id-\($0)" })
    #expect(ledger.delivered.count == RecapAlertLedger.limit)
    #expect(ledger.delivered.last == "id-\(RecapAlertLedger.limit + 9)")
    #expect(!ledger.ids.contains("B"))
    let data = try? JSONEncoder().encode(ledger)
    #expect(data.flatMap { try? JSONDecoder().decode(RecapAlertLedger.self, from: $0) } == ledger)
}

/// What `KeeperRecapAlerts.announceAfterWake` does with the book, step by step: plan, add, record, clear, forget.
@Test func aRetryNeverAnnouncesTwiceAndARefusedAlertIsTriedAgain() async throws {
    let store = MemoryRecapStore()
    let clock = AskCounter()
    let book = RecapBook(store: store, index: EmptyRecapIndex(), marks: SwitchableMarks(), calendar: recapCalendar(),
                         now: { alertNow }, makeID: { clock.id() })
    _ = try await store.storeRecapEntry(alertEntry("E-1", kind: .recap, created: "2026-12-02 07:05", notify: true), stillCurrent: { true })
    _ = try await store.storeRecapEntry(alertEntry("E-2", kind: .prompt, created: "2026-12-02 07:06", notify: true), stillCurrent: { true })
    // A foreground catch-up's entry is never waiting to be announced.
    _ = try await store.storeRecapEntry(alertEntry("E-3", kind: .prompt, created: "2026-12-02 07:10", notify: false), stillCurrent: { true })
    let pending = try await book.alertCandidates()
    #expect(Set(pending.map(\.entryID)) == ["E-1", "E-2"])

    // The first wake: iOS refuses the alert. Nothing is recorded or cleared, so the next wake tries again, the same way.
    let first = RecapAlertPlan.make(pending: pending, settings: alertsOn, permission: .allowed, delivered: [], now: alertNow)
    #expect(first.announce.count == 2)
    let retry = RecapAlertPlan.make(pending: try await book.alertCandidates(), settings: alertsOn, permission: .allowed,
                                    delivered: [], now: alertNow)
    #expect(retry == first && retry.identifier == first.identifier)

    // The alert is added and recorded, and then the wake stops before the store is cleared.
    var ledger = RecapAlertLedger()
    ledger.record(first.announce.map(\.entryID))
    let afterCrash = RecapAlertPlan.make(pending: try await book.alertCandidates(), settings: alertsOn, permission: .allowed,
                                         delivered: ledger.ids, now: alertNow)
    #expect(afterCrash.announce.isEmpty)
    #expect(afterCrash.retire == ["E-1", "E-2"])

    // Cleared: nothing waits, and the ledger forgets them.
    try await book.markAnnounced(afterCrash.retire)
    ledger.forget(afterCrash.retire)
    #expect(try await book.alertCandidates().isEmpty)
    #expect(ledger.ids.isEmpty)
    // The alert's words never name a schedule, a prompt or a recording.
    #expect(first.body == "Your morning recap and 1 scheduled prompt are ready.")
    #expect(!(first.body ?? "").contains("Secret") && !(first.body ?? "").contains("Who said"))
    #expect(Set(RecapAlertRoute.history.userInfo.values).isDisjoint(with: ["Secret project name", "Who said what?"]))
}

@Test func theOwnersChoiceIsKeptWithoutText() throws {
    let data = try JSONEncoder().encode(alertsOn)
    #expect(try JSONDecoder().decode(RecapAlertSettings.self, from: data) == alertsOn)
    let json = String(decoding: data, as: UTF8.self)
    #expect(json.contains("enabled") && json.contains("since"))
}

/// Each wake owns its delivery. An expired wake must finish its ledger update before the next read.
@Test @MainActor func overlappingRecapWakesKeepTheirOwnCancellation() async {
    let delivery = RecapAlertDelivery()
    var events: [String] = []
    let (started, signal) = AsyncStream<Void>.makeStream()
    var starts = started.makeAsyncIterator()
    var release: CheckedContinuation<Void, Never>?
    let first = Task { @MainActor in
        await delivery.run {
            events.append("posted")
            await withCheckedContinuation { pause in
                release = pause
                signal.yield(())
            }
            events.append("recorded")
        }
    }
    _ = await starts.next()
    first.cancel()
    let expired = Task { @MainActor in
        signal.yield(())
        await delivery.run { events.append("expired") }
    }
    _ = await starts.next()
    expired.cancel()
    let next = Task { @MainActor in
        signal.yield(())
        await delivery.run { events.append("next") }
        return events
    }
    _ = await starts.next()
    #expect(events == ["posted"])
    release?.resume()
    await first.value
    await expired.value
    let atCompletion = await next.value
    #expect(atCompletion == ["posted", "recorded", "next"])
    await delivery.run { events.append("retry") }
    #expect(events == ["posted", "recorded", "next", "retry"])
}
