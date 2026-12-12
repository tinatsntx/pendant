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
        let first = try #require(slot.begin())
        #expect(slot.begin() == nil, "a second import must not start while one runs")
        #expect(slot.phase == .running(stopping: nil))
        #expect(slot.finish(first, "done"))
        #expect(slot.phase == .ended("done", stopCause: nil))
        #expect(slot.begin() != nil, "a new import may start once the last one ended")
    }

    @Test func aLateResultFromAnEarlierImportIsDropped() throws {
        var slot = HistoryImportSlot<String>()
        let first = try #require(slot.begin())
        #expect(slot.finish(first, "first"))
        let second = try #require(slot.begin())
        #expect(!slot.finish(first, "late"), "the earlier import's ticket must not end the running one")
        #expect(slot.isRunning)
        #expect(slot.finish(second, "second"))
        #expect(slot.phase == .ended("second", stopCause: nil))
        #expect(!slot.finish(second, "again"))
        #expect(slot.phase == .ended("second", stopCause: nil))
    }

    @Test func stopIsAskedOnceAndItsCauseIsKept() throws {
        var slot = HistoryImportSlot<String>()
        #expect(!slot.stop(.owner), "nothing to stop")
        let ticket = try #require(slot.begin())
        #expect(!slot.isStopping)
        #expect(slot.stop(.locked))
        #expect(slot.isStopping)
        #expect(!slot.stop(.owner), "a second stop changes nothing")
        #expect(slot.phase == .running(stopping: .locked))
        #expect(slot.finish(ticket, "cancelled"))
        #expect(slot.phase == .ended("cancelled", stopCause: .locked))
        #expect(!slot.isStopping)
        #expect(!slot.stop(.background), "an ended import can't be stopped")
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
        #expect(search.update("   ") == nil)
        #expect(search.results == .idle)
        let kite = try #require(search.update(" kite "))
        #expect(search.phrase == "kite")
        #expect(search.results == .searching)
        #expect(search.update("kite") == nil, "the same phrase isn't searched twice")
        let kites = try #require(search.update("kites"))
        // The slower first search lands after the second began: dropped.
        #expect(!search.found([hit("ll-a", ordinal: 3, text: "kite")], for: kite))
        #expect(search.results == .searching)
        let found = [hit("ll-b", ordinal: 1, text: "two kites")]
        #expect(search.found(found, for: kites))
        #expect(search.results == .found(found))
        #expect(!search.failed("late", for: kite))
        #expect(search.results == .found(found))
    }

    @Test func clearingThePhraseDropsASearchUnderWay() throws {
        var search = HistorySearchState()
        let ticket = try #require(search.update("kite"))
        #expect(search.update("") == nil)
        #expect(!search.found([hit("ll-a", ordinal: 3, text: "kite")], for: ticket))
        #expect(search.results == .idle)
        #expect(search.phrase.isEmpty)
    }

    @Test func anImportEndingSearchesThePhraseAgain() throws {
        var search = HistorySearchState()
        #expect(search.historyChanged() == nil, "no phrase, nothing to search")
        let before = try #require(search.update("kite"))
        let after = try #require(search.historyChanged())
        #expect(!search.found([], for: before), "results read before the import ended are stale")
        #expect(search.found([hit("ll-a", ordinal: 3, text: "kite")], for: after))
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
        let page = try #require(HistoryEntryPage(entry: entry, link: try #require(HistoryEntryLink(entryID: entry.id))))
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
        let page = try #require(HistoryEntryPage(entry: entry, link: try #require(HistoryEntryLink(found))))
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
