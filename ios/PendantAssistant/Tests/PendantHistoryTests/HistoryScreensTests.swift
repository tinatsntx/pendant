import Foundation
import PendantModels
import Testing
@testable import PendantHistory

// What the Limitless history screens decide (phase 6a-2, docs/keeper-ai-design.md §21), on synthetic values: one
// import at a time, stale results dropped, the right entry and segment opened, days by zone, and the on-device source
// check that keeps anything but imported history off these screens. These run on Linux and macOS.

private let recordingID = "dev:1:e1:10:0"

private func entryID(_ lifelog: String) -> String { HistoryIdentifiers.entryID(lifelogID: lifelog) }

private func date(_ text: String) -> Date { HistoryTime.parse(text)! }

private func hit(_ lifelog: String, ordinal: Int, text: String) -> HistorySearchHit {
    let id = entryID(lifelog)
    return HistorySearchHit(entryID: id, entryTitle: "Synthetic \(lifelog)", entryStart: date("2026-10-01T09:00:00-05:00"),
                            segment: HistorySegment(ordinal: ordinal, kind: .paragraph, text: text),
                            segmentHash: HistoryIdentifiers.segmentHash(entryID: id, ordinal: ordinal, text: text))
}

private func standup() -> HistoryEntry {
    HistoryEntry(id: entryID("ll-a"), title: "Synthetic standup", start: date("2026-10-01T09:00:00-05:00"),
                 end: date("2026-10-01T09:30:00-05:00"), sourceDay: "2026-10-01", timeZone: "America/Chicago",
                 complete: true, updated: nil, segments: [
                    HistorySegment(ordinal: 0, kind: .title, text: "Synthetic standup"),
                    HistorySegment(ordinal: 1, kind: .heading1, text: "Synthetic standup"),
                    HistorySegment(ordinal: 2, kind: .heading2, depth: 1, text: "Plans"),
                    HistorySegment(ordinal: 3, kind: .blockquote, depth: 9, text: "The purple kite flew.", speaker: "Speaker A",
                                   start: date("2026-10-01T09:01:00-05:00")),
                 ])
}

@Suite struct HistoryImportSlotTests {
    @Test func onlyOneImportRunsAtATime() throws {
        var slot = HistoryImportSlot<String>()
        #expect(!slot.isRunning)
        let started = slot.begin()
        let first = try #require(started)
        let overlap = slot.begin()
        #expect(overlap == nil, "a second import must not start while one runs")
        #expect(slot.phase == .running(stopping: nil))
        let finished = slot.finish(first, "done")
        #expect(finished)
        #expect(slot.phase == .ended("done", stopCause: nil))
        let restart = slot.begin()
        #expect(restart != nil, "a new import may start once the last one ended")
    }

    @Test func aLateResultFromAnEarlierImportIsDropped() throws {
        var slot = HistoryImportSlot<String>()
        let firstTicket = slot.begin()
        let first = try #require(firstTicket)
        let finishedFirst = slot.finish(first, "first")
        #expect(finishedFirst)
        let secondTicket = slot.begin()
        let second = try #require(secondTicket)
        let acceptedLateResult = slot.finish(first, "late")
        #expect(!acceptedLateResult, "the earlier import's ticket must not end the running one")
        #expect(slot.isRunning)
        let finishedSecond = slot.finish(second, "second")
        #expect(finishedSecond)
        #expect(slot.phase == .ended("second", stopCause: nil))
        let acceptedDuplicate = slot.finish(second, "again")
        #expect(!acceptedDuplicate)
        #expect(slot.phase == .ended("second", stopCause: nil))
    }

    @Test func stopIsAskedOnceAndItsCauseIsKept() throws {
        var slot = HistoryImportSlot<String>()
        let stoppedBeforeStart = slot.stop(.owner)
        #expect(!stoppedBeforeStart, "nothing to stop")
        let started = slot.begin()
        let ticket = try #require(started)
        #expect(!slot.isStopping)
        let stoppedForLock = slot.stop(.locked)
        #expect(stoppedForLock)
        #expect(slot.isStopping)
        let stoppedAgain = slot.stop(.owner)
        #expect(!stoppedAgain, "a second stop changes nothing")
        #expect(slot.phase == .running(stopping: .locked))
        let finished = slot.finish(ticket, "cancelled")
        #expect(finished)
        #expect(slot.phase == .ended("cancelled", stopCause: .locked))
        #expect(!slot.isStopping)
        let stoppedAfterEnd = slot.stop(.background)
        #expect(!stoppedAfterEnd, "an ended import can't be stopped")
    }
}

@Suite struct HistoryReadTests {
    @Test func onlyTheLatestReadIsShown() {
        var clock = HistoryReadClock()
        let older = clock.begin()
        let newer = clock.begin()
        #expect(!clock.accepts(older))
        #expect(clock.accepts(newer))
    }

    @Test func aReadMadeBeforeTheHistoryChangedIsDropped() {
        var clock = HistoryReadClock()
        let before = clock.begin()
        clock.historyChanged()
        #expect(!clock.accepts(before))
        let after = clock.begin()
        #expect(clock.accepts(after))
    }

    @Test func searchShowsOnlyTheLatestPhrasesResults() throws {
        var search = HistorySearchState()
        let blank = search.update("   ")
        #expect(blank == nil)
        #expect(search.results == .idle)
        let firstTicket = search.update(" kite ")
        let kite = try #require(firstTicket)
        #expect(search.phrase == "kite")
        #expect(search.results == .searching)
        let repeatTicket = search.update("kite")
        #expect(repeatTicket == nil, "the same phrase isn't searched twice")
        let secondTicket = search.update("kites")
        let kites = try #require(secondTicket)
        // The slower first search lands after the second began: dropped.
        let acceptedLateResult = search.found([hit("ll-a", ordinal: 3, text: "kite")], for: kite)
        #expect(!acceptedLateResult)
        #expect(search.results == .searching)
        let found = [hit("ll-b", ordinal: 1, text: "two kites")]
        let acceptedLatest = search.found(found, for: kites)
        #expect(acceptedLatest)
        #expect(search.results == .found(found))
        let acceptedLateError = search.failed("late", for: kite)
        #expect(!acceptedLateError)
        #expect(search.results == .found(found))
    }

    @Test func aFailedSearchCanRetryTheSamePhrase() throws {
        var search = HistorySearchState()
        let started = search.update("kite")
        let first = try #require(started)
        search.failed("locked", for: first)
        #expect(search.results == .failed("locked"))
        let retried = search.update("kite")
        let retry = try #require(retried)
        #expect(search.results == .searching)
        let late = search.found([], for: first)
        #expect(!late)
        let accepted = search.found([], for: retry)
        #expect(accepted)
        let duplicate = search.update("kite")
        #expect(duplicate == nil)
    }

    @Test func clearingThePhraseDropsASearchUnderWay() throws {
        var search = HistorySearchState()
        let started = search.update("kite")
        let ticket = try #require(started)
        let cleared = search.update("")
        #expect(cleared == nil)
        let acceptedAfterClear = search.found([hit("ll-a", ordinal: 3, text: "kite")], for: ticket)
        #expect(!acceptedAfterClear)
        #expect(search.results == .idle)
        #expect(search.phrase.isEmpty)
    }

    @Test func anImportEndingSearchesThePhraseAgain() throws {
        var search = HistorySearchState()
        let withoutPhrase = search.historyChanged()
        #expect(withoutPhrase == nil, "no phrase, nothing to search")
        let originalTicket = search.update("kite")
        let before = try #require(originalTicket)
        let refreshedTicket = search.historyChanged()
        let after = try #require(refreshedTicket)
        let acceptedStale = search.found([], for: before)
        #expect(!acceptedStale, "results read before the import ended are stale")
        let acceptedFresh = search.found([hit("ll-a", ordinal: 3, text: "kite")], for: after)
        #expect(acceptedFresh)
    }

    @Test func phrasesAreTrimmedAndBounded() {
        #expect(HistorySearchState.normalized("  purple kite \n") == "purple kite")
        #expect(HistorySearchState.normalized(" \n ") == nil)
        #expect(HistorySearchState.normalized(String(repeating: "a", count: 1_001)) == nil)
        #expect(HistorySearchState.normalized("a\u{0}b") == nil)
    }
}

@Suite struct HistoryRouteTests {
    @Test func onlyImportedIDsOpenAsHistory() {
        #expect(HistoryEntryLink(entryID: recordingID) == nil)
        #expect(HistoryEntryLink(entryID: ImportedHistorySource.prefix + "zz") == nil)
        #expect(HistoryEntryLink(entryID: "LIMITLESS-HISTORY/" + String(repeating: "a", count: 64)) == nil)
        #expect(HistoryEntryLink(entryID: entryID("ll-a"), segment: -1) == nil)
        let link = HistoryEntryLink(entryID: entryID("ll-a"))
        #expect(link?.segment == nil)
        #expect(HistoryEntryLink(entryID: entryID("ll-a"), segment: nil, segmentHash: "x")?.segmentHash == nil)
    }

    @Test func aHitOpensItsOwnEntryAndSegment() throws {
        let found = hit("ll-a", ordinal: 3, text: "The purple kite flew.")
        let link = try #require(HistoryEntryLink(found))
        #expect(link.entryID == entryID("ll-a"))
        #expect(link.segment == 3)
        #expect(link.segmentHash == found.segmentHash)
        let summary = HistoryEntrySummary(id: entryID("ll-b"), title: "Lunch", start: date("2026-10-01T11:00:00-05:00"),
                                          end: date("2026-10-01T11:10:00-05:00"), complete: true, sourceDay: "2026-10-01")
        #expect(HistoryEntryLink(summary)?.entryID == summary.id)
        #expect(HistoryEntryLink(summary)?.segment == nil)
    }

    @Test func aDayIsARealDateInAZone() throws {
        #expect(HistoryDayLink(day: "2026-02-30", timeZone: utc) == nil)
        #expect(HistoryDayLink(day: "26-10-01", timeZone: utc) == nil)
        let day = try #require(HistoryDayLink(day: "2026-10-01", timeZone: chicago))
        #expect(day.timeZoneID == "America/Chicago")
        #expect(day.start == date("2026-10-01T00:00:00-05:00"))
    }
}

@Suite struct HistoryDayListTests {
    @Test func daysAreNewestFirstAndOnce() {
        #expect(HistoryDays.newestFirst(["2026-10-01", "2026-10-03", "2026-10-01", "nonsense", "2026-10-02"])
                == ["2026-10-03", "2026-10-02", "2026-10-01"])
    }

    @Test func instantsFallOnTheirLocalDay() {
        // 23:30 in Chicago on Oct 1 is Oct 2 in UTC: the zone decides the day it is listed on.
        let late = date("2026-10-01T23:30:00-05:00")
        let morning = date("2026-10-01T09:00:00-05:00")
        #expect(HistoryDays.names(of: [late, morning], in: chicago) == ["2026-10-01"])
        #expect(HistoryDays.names(of: [late, morning], in: utc) == ["2026-10-02", "2026-10-01"])
    }
}

@Suite struct HistoryEntryPageTests {
    @Test func theTitleIsTheHeadingAndEverySegmentIsARowVerbatim() throws {
        let entry = standup()
        let link = try #require(HistoryEntryLink(entryID: entry.id))
        let page = try #require(HistoryEntryPage(entry: entry, link: link))
        #expect(page.title == "Synthetic standup")
        #expect(page.sourceLabel == "Limitless history")
        #expect(page.match == .start)
        #expect(page.rows.map(\.ordinal) == [1, 2, 3])
        #expect(page.rows.map(\.text) == ["Synthetic standup", "Plans", "The purple kite flew."])
        #expect(page.rows[0].isHeading && page.rows[1].isHeading && !page.rows[2].isHeading)
        #expect(page.rows[2].speaker == "Speaker A")
        #expect(page.rows[2].indent == HistoryEntryPage.deepestIndent)
        #expect(page.rows.allSatisfy { !$0.isMatch })
    }

    @Test func aHitOpensAtItsSegment() throws {
        let entry = standup()
        let found = HistorySearchHit(entryID: entry.id, entryTitle: entry.title, entryStart: entry.start, segment: entry.segments[3],
                                     segmentHash: HistoryIdentifiers.segmentHash(entryID: entry.id, ordinal: 3,
                                                                                 text: entry.segments[3].text))
        let link = try #require(HistoryEntryLink(found))
        let page = try #require(HistoryEntryPage(entry: entry, link: link))
        #expect(page.match == .row(3))
        #expect(page.rows.filter(\.isMatch).map(\.ordinal) == [3])
    }

    @Test func aHitInTheTitleMarksTheHeading() throws {
        let entry = standup()
        let link = try #require(HistoryEntryLink(entryID: entry.id, segment: 0,
                                                 segmentHash: HistoryIdentifiers.segmentHash(entryID: entry.id, ordinal: 0,
                                                                                             text: "Synthetic standup")))
        let page = try #require(HistoryEntryPage(entry: entry, link: link))
        #expect(page.match == .title)
        #expect(page.rows.allSatisfy { !$0.isMatch })
    }

    @Test func aSegmentThatChangedSinceTheSearchIsSaidSo() throws {
        let entry = standup()
        let stale = try #require(HistoryEntryLink(entryID: entry.id, segment: 3,
                                                  segmentHash: HistoryIdentifiers.segmentHash(entryID: entry.id, ordinal: 3,
                                                                                              text: "An older sentence.")))
        #expect(HistoryEntryPage(entry: entry, link: stale)?.match == .changed)
        let gone = try #require(HistoryEntryLink(entryID: entry.id, segment: 42))
        let page = try #require(HistoryEntryPage(entry: entry, link: gone))
        #expect(page.match == .changed)
        #expect(page.rows.allSatisfy { !$0.isMatch })
    }

    @Test func aLinkToAnotherEntryMakesNoPage() throws {
        let other = try #require(HistoryEntryLink(entryID: entryID("ll-z")))
        #expect(HistoryEntryPage(entry: standup(), link: other) == nil)
    }
}

@Suite struct HistoryOnDeviceTests {
    private func summary(_ id: String) -> HistoryEntrySummary {
        HistoryEntrySummary(id: id, title: "Synthetic", start: date("2026-10-01T09:00:00-05:00"),
                            end: date("2026-10-01T09:30:00-05:00"), complete: true, sourceDay: "2026-10-01")
    }

    @Test func onlyWellFormedImportedItemsReachTheScreens() async {
        let imported = summary(entryID("ll-a"))
        let kept = await HistoryOnDevice.entries([summary(recordingID), imported, summary(ImportedHistorySource.prefix + "zz"),
                                                  summary(" limitless-history/x"), summary("")])
        #expect(kept == [imported])
    }

    @Test func hitsAndEntriesPassTheSameCheck() async {
        let good = hit("ll-a", ordinal: 1, text: "kite")
        var forged = good
        forged.entryID = recordingID
        #expect(await HistoryOnDevice.hits([forged, good]) == [good])
        var entry = standup()
        #expect(await HistoryOnDevice.entry(entry) == entry)
        entry.id = recordingID
        #expect(await HistoryOnDevice.entry(entry) == nil)
        #expect(await HistoryOnDevice.entry(nil) == nil)
    }

    @Test func whatTheScreensShowIsStillRefusedOffThePhone() async {
        let items = [hit("ll-a", ordinal: 1, text: "kite")].map { $0.sourced($0.segmentHash) }
        let leaving = await SourceCheck.filter(items, marks: FixedPrivacyMarks(privateIDs: []), destination: .offPhone)
        #expect(leaving.allowed.isEmpty)
    }
}
