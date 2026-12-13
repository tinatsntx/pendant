#if canImport(SQLite3)
import Foundation
import PendantModels
import Testing
@testable import PendantHistory

// The history store on synthetic exports: import, re-import, overlaps, lookups, audio, faults, reopening and
// the source check. macOS only (SQLite3), as for the Ask store.

private struct InjectedStop: Error {}

/// A store in its own support folder.
private struct StoreRig {
    let temp = TemporaryFolder()
    let support: URL
    let store: LimitlessHistoryStore

    init(includeInBackup: Bool = false) {
        support = temp.url.appendingPathComponent("Support", isDirectory: true)
        store = LimitlessHistoryStore(support: support, includeInBackup: includeInBackup)
    }

    func export(_ name: String = "api-export") throws -> ExportFixture { try standardExport(in: temp, name: name) }
}

/// Throws at the nth call of a named step.
private final class Fault: @unchecked Sendable {
    private let lock = NSLock()
    private var seen: [String: Int] = [:]
    let step: String
    let at: Int

    init(step: String, at: Int) {
        self.step = step
        self.at = at
    }

    func check(_ name: String) throws {
        let count = lock.withLock { () -> Int in
            seen[name, default: 0] += 1
            return seen[name]!
        }
        if name == step && count == at { throw InjectedStop() }
    }
}

@Suite struct HistoryStoreTests {
    @Test func anExportIsImportedWithLookupsByDayPhraseAndTime() async throws {
        let rig = StoreRig()
        let export = try rig.export()
        let report = try await rig.store.importFolder(at: export.root)
        #expect(report.state == .complete)
        #expect(report.daysRead == 3)
        #expect(report.daysSaved == 3)
        #expect(report.entriesAdded == 5)
        #expect(report.clipsAdded == 1)
        #expect(report.emptyWindows == 1)
        #expect(report.problems == [HistoryProblem(.dayIncomplete, day: "2026-10-03")])

        let october1 = try await rig.store.entries(onDay: "2026-10-01", timeZone: chicago)
        #expect(october1.map(\.title) == ["Synthetic standup", "Lunch order", "Late call"])
        #expect(october1.allSatisfy { $0.sourceLabel == "Limitless history" && ImportedHistorySource.isWellFormed($0.id) })
        // The late call starts on Oct 1 in Chicago, which is Oct 2 in UTC: it is listed once, on its own start day.
        #expect(try await rig.store.entries(onDay: "2026-10-02", timeZone: chicago).map(\.title) == ["Morning walk"])
        #expect(try await rig.store.entries(onDay: "2026-10-02", timeZone: utc).map(\.title) == ["Late call", "Morning walk"])
        #expect(try await rig.store.dayNames(timeZone: chicago) == ["2026-10-01", "2026-10-02", "2026-10-03"])

        let standup = try #require(try await rig.store.entry(id: october1[0].id))
        #expect(standup.segments.map(\.kind) == [.title, .heading1, .heading2, .blockquote, .blockquote])
        #expect(standup.segments[3].speaker == "Speaker A")
        #expect(standup.complete)
        #expect(standup.timeZone == "America/Chicago")

        // Phrase search: words in order, any case, diacritics ignored.
        let kite = try await rig.store.search(phrase: "PURPLE kite")
        #expect(kite.count == 1)
        #expect(kite.first?.entryID == standup.id)
        #expect(kite.first?.segment.ordinal == 3)
        #expect(kite.first?.segmentHash == HistoryIdentifiers.segmentHash(entryID: standup.id, ordinal: 3,
                                                                          text: "The purple kite flew over the synthetic harbour."))
        #expect(try await rig.store.search(phrase: "cafe notes").count == 1)
        #expect(try await rig.store.search(phrase: "kite purple").isEmpty)
        // Search syntax in the phrase is only words.
        #expect(try await rig.store.search(phrase: "\" OR synthetic").isEmpty)
        #expect(try await rig.store.search(phrase: "   ").isEmpty)
        #expect(try await rig.store.search(phrase: "synthetic", limit: 2).count == 2)

        // Audio by interval, inside the history's own folder, verified.
        let morning = DateInterval(start: try #require(HistoryTime.parse("2026-10-01T09:00:00-05:00")), duration: 600)
        let clips = try await rig.store.clips(overlapping: morning)
        #expect(clips.count == 1)
        let clip = try #require(clips.first)
        #expect(clip.digest == HistoryDigest.hex(fakeOgg("one")))
        #expect(clip.fileURL.path.hasPrefix(rig.store.directory.resolvingSymlinksInPath().path)
                || clip.fileURL.path.contains("/Limitless History/audio/"))
        #expect(try Data(contentsOf: clip.fileURL) == fakeOgg("one"))
        #expect(try await rig.store.verify(clip))
        let evening = DateInterval(start: try #require(HistoryTime.parse("2026-10-01T18:00:00-05:00")), duration: 600)
        #expect(try await rig.store.clips(overlapping: evening).isEmpty)
    }

    /// Phase 6a-4: on-device Ask's date scope reads only segments that start in its interval (a segment's own start,
    /// else its entry's), from the same index, and every hit carries its entry's end for judging Private days.
    @Test func searchCanBeBoundedToSegmentsStartingInAnInterval() async throws {
        let rig = StoreRig()
        _ = try await rig.store.importFolder(at: try rig.export().root)
        let synthetic = try await rig.store.search(phrase: "synthetic", limit: 500)
        #expect(!synthetic.isEmpty)
        #expect(synthetic.allSatisfy { hit in hit.entryEnd.map { $0 >= hit.entryStart } ?? false })
        let call = try #require(try await rig.store.search(phrase: "past midnight").first)
        #expect(call.entryEnd == HistoryTime.parse("2026-10-02T00:30:00-05:00"))

        // The morning of Oct 1 in Chicago holds the standup, not lunch.
        let morning = DateInterval(start: try #require(HistoryTime.parse("2026-10-01T08:00:00-05:00")),
                                   end: try #require(HistoryTime.parse("2026-10-01T10:00:00-05:00")))
        #expect(try await rig.store.search(phrase: "purple kite", startingIn: morning).count == 1)
        #expect(try await rig.store.search(phrase: "noodles", startingIn: morning).isEmpty)
        #expect(try await rig.store.search(phrase: "noodles").count == 1)
        // The interval's start is included and its end excluded.
        let kite = try #require(HistoryTime.parse("2026-10-01T09:01:00-05:00"))
        #expect(try await rig.store.search(phrase: "purple kite", startingIn: DateInterval(start: kite, duration: 1)).count == 1)
        #expect(try await rig.store.search(phrase: "purple kite",
                                           startingIn: DateInterval(start: kite.addingTimeInterval(-60), end: kite)).isEmpty)
        // The late call, which runs past midnight, is found by when it starts.
        let lateCall = DateInterval(start: try #require(HistoryTime.parse("2026-10-01T23:00:00-05:00")), duration: 3600)
        #expect(try await rig.store.search(phrase: "past midnight", startingIn: lateCall).count == 1)
        let nextMorning = DateInterval(start: try #require(HistoryTime.parse("2026-10-02T06:00:00-05:00")), duration: 3600)
        #expect(try await rig.store.search(phrase: "past midnight", startingIn: nextMorning).isEmpty)
    }

    @Test func searchFiltersEntriesBeforeLimitingMentions() async throws {
        let rig = StoreRig()
        _ = try await rig.store.importFolder(at: try rig.export().root)
        let hits = try await rig.store.search(phrase: "synthetic")
        let first = try #require(hits.first)
        let other = try #require(hits.first { $0.entryID != first.entryID })
        let scoped = try await rig.store.search(phrase: "synthetic", limit: 1, entryIDs: [other.entryID])
        #expect(scoped == [other])
        #expect(try await rig.store.search(phrase: "synthetic", entryIDs: []).isEmpty)
        let ids = Set([first.entryID, other.entryID])
        let day = DateInterval(start: first.entryStart, duration: 86400)
        let filtered = try await rig.store.search(phrase: "synthetic", startingIn: day, entryIDs: ids)
        let expected = hits.filter { hit in
            let start = hit.segment.start ?? hit.entryStart
            return ids.contains(hit.entryID) && day.start <= start && start < day.end
        }
        #expect(filtered == expected)
    }

    @Test func importingTheSameFolderAgainAddsNothing() async throws {
        let rig = StoreRig()
        let export = try rig.export()
        _ = try await rig.store.importFolder(at: export.root)
        let before = try await rig.store.counts()
        let again = try await rig.store.importFolder(at: export.root)
        #expect(again.state == .complete)
        #expect(again.entriesAdded == 0)
        #expect(again.entriesChanged == 0)
        #expect(again.entriesRemoved == 0)
        #expect(again.entriesUnchanged == 5)
        #expect(again.clipsAdded == 0)
        #expect(again.clipsUnchanged == 1)
        let after = try await rig.store.counts()
        #expect(after.entries == before.entries && after.segments == before.segments && after.clips == before.clips)
        #expect(try await rig.store.imports().count == 2)
        // The audio folder holds one file.
        let audio = rig.store.directory.appendingPathComponent("audio")
        #expect(try FileManager.default.contentsOfDirectory(atPath: audio.path).count == 1)
    }

    /// Two exports that overlap, with the same lifelog in different day folders: each is kept once.
    @Test func overlappingExportsKeepEachLifelogOnce() async throws {
        let rig = StoreRig()
        let first = try rig.export("first")
        _ = try await rig.store.importFolder(at: first.root)
        // A second export run in UTC: the late call lands in the 2026-10-02 folder, beside a new lifelog.
        let second = ExportFixture(in: rig.temp, name: "second")
        try second.lifelogDay("2026-10-02", pages: [[
            lifelog("ll-c", start: "2026-10-01T23:30:00-05:00", end: "2026-10-02T00:30:00-05:00", title: "Late call",
                    contents: [node("paragraph", "A synthetic call that runs past midnight.")]),
            lifelog("ll-f", start: "2026-10-02T12:00:00-05:00", end: "2026-10-02T12:10:00-05:00", title: "Afternoon",
                    contents: [node("paragraph", "Synthetic afternoon tea.")]),
        ]], timezone: "UTC")
        let report = try await rig.store.importFolder(at: second.root)
        #expect(report.entriesAdded == 1)
        #expect(report.entriesUnchanged == 1)
        #expect(try await rig.store.counts().entries == 6)
        #expect(try await rig.store.entries(onDay: "2026-10-01", timeZone: chicago).filter { $0.title == "Late call" }.count == 1)
        #expect(try await rig.store.entries(onDay: "2026-10-02", timeZone: chicago).map(\.title) == ["Morning walk", "Afternoon"])
        #expect(try await rig.store.search(phrase: "past midnight").count == 1)
    }

    /// Today's provisional read is replaced by the complete day, and an older provisional read never
    /// replaces the complete one.
    @Test func aCompleteDayReplacesItsProvisionalReadAndIsNeverDowngraded() async throws {
        let rig = StoreRig()
        let today = ExportFixture(in: rig.temp, name: "today")
        try today.lifelogDay("2026-10-03", pages: [[
            lifelog("keep", start: "2026-10-03T07:00:00-05:00", end: "2026-10-03T07:05:00-05:00", title: "Early",
                    contents: [node("paragraph", "Synthetic early words.")]),
            lifelog("gone", start: "2026-10-03T08:00:00-05:00", end: "2026-10-03T08:05:00-05:00", title: "Merged away",
                    contents: [node("paragraph", "Synthetic words later merged.")]),
        ]], complete: false)
        let provisional = try await rig.store.importFolder(at: today.root)
        #expect(provisional.entriesAdded == 2)
        #expect(try await rig.store.entries(onDay: "2026-10-03", timeZone: chicago).allSatisfy { !$0.complete })

        let done = ExportFixture(in: rig.temp, name: "done")
        try done.lifelogDay("2026-10-03", pages: [[
            lifelog("keep", start: "2026-10-03T07:00:00-05:00", end: "2026-10-03T07:05:00-05:00", title: "Early",
                    contents: [node("paragraph", "Synthetic early words.")]),
            lifelog("late", start: "2026-10-03T20:00:00-05:00", end: "2026-10-03T20:05:00-05:00", title: "Evening",
                    contents: [node("paragraph", "Synthetic evening words.")]),
        ]])
        let complete = try await rig.store.importFolder(at: done.root)
        #expect(complete.entriesAdded == 1)
        #expect(complete.entriesRemoved == 1)
        let listed = try await rig.store.entries(onDay: "2026-10-03", timeZone: chicago)
        #expect(listed.map(\.title) == ["Early", "Evening"])
        #expect(listed.allSatisfy { $0.complete })
        #expect(try await rig.store.search(phrase: "later merged").isEmpty)

        // The old provisional folder again: the complete day stays as it is.
        let again = try await rig.store.importFolder(at: today.root)
        #expect(again.entriesAdded == 0 && again.entriesRemoved == 0 && again.entriesChanged == 0)
        #expect(again.problems.contains(HistoryProblem(.dayAlreadyComplete, day: "2026-10-03")))
        #expect(again.state == .complete)
        #expect(try await rig.store.entries(onDay: "2026-10-03", timeZone: chicago).map(\.title) == ["Early", "Evening"])
    }

    /// A provisional copy of a lifelog in another day's folder never replaces its complete copy, and of two
    /// complete copies the later `updatedAt` wins whichever is imported last.
    @Test func incompleteCopiesNeverWinAndTheLaterUpdateDoes() async throws {
        let rig = StoreRig()
        let base = ExportFixture(in: rig.temp, name: "base")
        try base.lifelogDay("2026-10-01", pages: [[
            lifelog("u", start: "2026-10-01T09:00:00Z", end: "2026-10-01T09:10:00Z", title: "Version two",
                    updatedAt: "2026-10-05T09:00:00Z"),
        ]])
        _ = try await rig.store.importFolder(at: base.root)
        let provisional = ExportFixture(in: rig.temp, name: "provisional")
        try provisional.lifelogDay("2026-10-02", pages: [[
            lifelog("u", start: "2026-10-01T09:00:00Z", end: "2026-10-01T09:10:00Z", title: "Provisional", updatedAt: "2026-10-09T09:00:00Z"),
        ]], complete: false)
        _ = try await rig.store.importFolder(at: provisional.root)
        let id = HistoryIdentifiers.entryID(lifelogID: "u")
        #expect(try await rig.store.entry(id: id)?.title == "Version two")

        let older = ExportFixture(in: rig.temp, name: "older")
        try older.lifelogDay("2026-10-01", pages: [[
            lifelog("u", start: "2026-10-01T09:00:00Z", end: "2026-10-01T09:10:00Z", title: "Version one", updatedAt: "2026-10-02T09:00:00Z"),
        ]])
        #expect(try await rig.store.importFolder(at: older.root).entriesUnchanged == 1)
        #expect(try await rig.store.entry(id: id)?.title == "Version two")

        let newer = ExportFixture(in: rig.temp, name: "newer")
        try newer.lifelogDay("2026-10-01", pages: [[
            lifelog("u", start: "2026-10-01T09:00:00Z", end: "2026-10-01T09:10:00Z", title: "Version three", updatedAt: "2026-10-07T09:00:00Z"),
        ]])
        #expect(try await rig.store.importFolder(at: newer.root).entriesChanged == 1)
        #expect(try await rig.store.entry(id: id)?.title == "Version three")
        #expect(try await rig.store.search(phrase: "version two").isEmpty)
        #expect(try await rig.store.counts().entries == 1)
    }

    @Test func anUnreadableLifelogKeepsItsProvisionalCopyUntilAValidUpdate() async throws {
        let rig = StoreRig()
        let day = "2026-10-03"
        let start = "2026-10-03T09:00:00Z"
        let id = HistoryIdentifiers.entryID(lifelogID: "saved")
        let folder = ExportFixture(in: rig.temp)
        func write(_ title: String, startTime: String, complete: Bool) throws {
            let row = lifelog("saved", start: startTime, end: "2026-10-03T09:10:00Z", title: title)
            try folder.lifelogDay(day, pages: [[row]], complete: complete)
        }
        try write("Synthetic cedar", startTime: start, complete: false)
        let initial = try await rig.store.importFolder(at: folder.root)
        try #require(initial.entriesAdded == 1)
        try write("Unreadable update", startTime: "invalid", complete: true)
        let partial = try await rig.store.importFolder(at: folder.root)
        #expect(partial.state == .partial)
        #expect(partial.problems.contains(HistoryProblem(.lifelogUnusable, day: day)))
        #expect(partial.entriesRemoved == 0)
        await rig.store.close()
        #expect(try await rig.store.entry(id: id)?.title == "Synthetic cedar")
        #expect(try await rig.store.search(phrase: "cedar").count == 1)
        try write("Corrected entry", startTime: start, complete: true)
        let repaired = try await rig.store.importFolder(at: folder.root)
        #expect(repaired.state == .complete)
        #expect(try await rig.store.entry(id: id)?.title == "Corrected entry")
        #expect(try await rig.store.search(phrase: "cedar").isEmpty)
        #expect(try await rig.store.counts().entries == 1)
    }

    @Test func aLaterTimestampWithIdenticalTextStillPreventsAnOlderOverwrite() async throws {
        let rig = StoreRig()
        let folder = ExportFixture(in: rig.temp)
        let id = HistoryIdentifiers.entryID(lifelogID: "updated")
        func write(_ title: String, updated: String) throws {
            let row = lifelog("updated", start: "2026-10-03T09:00:00Z", end: "2026-10-03T09:10:00Z",
                              title: title, updatedAt: updated)
            try folder.lifelogDay("2026-10-03", pages: [[row]])
        }
        try write("Current title", updated: "2026-10-04T09:00:00Z")
        _ = try await rig.store.importFolder(at: folder.root)
        let newest = "2026-10-06T09:00:00Z"
        try write("Current title", updated: newest)
        _ = try await rig.store.importFolder(at: folder.root)
        await rig.store.close()
        #expect(try await rig.store.entry(id: id)?.updated == HistoryTime.parse(newest))
        try write("Superseded title", updated: "2026-10-05T09:00:00Z")
        let older = try await rig.store.importFolder(at: folder.root)
        #expect(older.entriesUnchanged == 1)
        #expect(try await rig.store.entry(id: id)?.title == "Current title")
        #expect(try await rig.store.search(phrase: "superseded").isEmpty)
    }

    @Test func settingAsideTheDatabaseAlsoPreservesItsAudio() async throws {
        let rig = StoreRig()
        let folder = try rig.export()
        let first = try await rig.store.importFolder(at: folder.root)
        try #require(first.clipsAdded == 1)
        try await rig.store.executeForTests("PRAGMA user_version = 2")
        await rig.store.close()
        try await rig.store.open()
        try #require(await rig.store.setAside.count == 1)
        #expect(try await rig.store.counts().clips == 0)
        let other = ExportFixture(in: rig.temp, name: "other")
        try other.lifelogDay("2026-10-04", pages: [[]])
        _ = try await rig.store.importFolder(at: other.root)
        await rig.store.close()
        try await rig.store.open()
        let paths = try FileManager.default.subpathsOfDirectory(atPath: rig.support.path)
        let audio = try paths.filter { $0.hasSuffix(".ogg") }.map { try Data(contentsOf: rig.support.appendingPathComponent($0)) }
        #expect(audio == [fakeOgg("one")])
    }

    @Test func anUnavailableVaultStopsBeforeSavingTheDayAndAllowsRetry() async throws {
        let rig = StoreRig()
        let folder = try rig.export()
        try await rig.store.open()
        let audio = rig.store.directory.appendingPathComponent("audio")
        let parked = rig.temp.url.appendingPathComponent("parked")
        try FileManager.default.moveItem(at: audio, to: parked)
        let report = try await rig.store.importFolder(at: folder.root)
        try FileManager.default.moveItem(at: parked, to: audio)
        #expect(report.problems.contains(HistoryProblem(.audioNotSaved, day: "2026-10-01")))
        #expect(report.state == .stopped)
        #expect(report.stopReason == .unavailable)
        #expect(report.daysSaved == 0)
        #expect(try await rig.store.counts().entries == 0)
        let retry = try await rig.store.importFolder(at: folder.root)
        #expect(retry.entriesAdded == 5)
        #expect(retry.clipsAdded == 1)
    }

    @Test(arguments: [true, false])
    func aCompleteDayInAnotherZoneDoesNotDiscardALateEntry(completeFirst: Bool) async throws {
        let rig = StoreRig()
        let local = ExportFixture(in: rig.temp, name: "local")
        let other = ExportFixture(in: rig.temp, name: "utc")
        let late = lifelog("late", start: "2026-10-01T23:30:00-05:00", end: "2026-10-01T23:55:00-05:00", title: "Late")
        let early = lifelog("early", start: "2026-10-01T09:00:00Z", end: "2026-10-01T09:05:00Z", title: "Early")
        try local.lifelogDay("2026-10-01", pages: [[late]], complete: false)
        try other.lifelogDay("2026-10-01", pages: [[early]], timezone: "UTC")
        for folder in (completeFirst ? [other, local] : [local, other]) {
            _ = try await rig.store.importFolder(at: folder.root)
        }
        await rig.store.close()
        #expect(try await rig.store.entries(onDay: "2026-10-01", timeZone: utc).map(\.title) == ["Early"])
        #expect(try await rig.store.entries(onDay: "2026-10-02", timeZone: utc).map(\.title) == ["Late"])
    }

    @Test func replayingOverlappingDaysDoesNotTemporarilyDowngradeALifelog() async throws {
        let rig = StoreRig()
        let folder = ExportFixture(in: rig.temp)
        let id = HistoryIdentifiers.entryID(lifelogID: "overnight")
        for (day, title) in [("2026-10-01", "Earlier"), ("2026-10-02", "Later")] {
            let row = lifelog("overnight", start: "2026-10-01T23:30:00-05:00", end: "2026-10-02T00:30:00-05:00", title: title)
            try folder.lifelogDay(day, pages: [[row]])
        }
        _ = try await rig.store.importFolder(at: folder.root)
        try #require(try await rig.store.entry(id: id)?.title == "Later")
        let again = try await rig.store.importFolder(at: folder.root)
        #expect(again.entriesChanged == 0)
        let fault = Fault(step: "history.day.commit", at: 2)
        await rig.store.setCheckpoint { try fault.check($0) }
        let stopped = try await rig.store.importFolder(at: folder.root)
        try #require(stopped.state == .stopped)
        await rig.store.close()
        #expect(try await rig.store.entry(id: id)?.title == "Later")
        #expect(try await rig.store.search(phrase: "earlier").isEmpty)
    }

    @Test func aConflictingRecheckStillRepairsTheStoredAudio() async throws {
        let rig = StoreRig()
        let folder = try rig.export()
        _ = try await rig.store.importFolder(at: folder.root)
        let start = "2026-10-01T08:00:00-05:00"
        let interval = DateInterval(start: try #require(HistoryTime.parse(start)), duration: 600)
        let clip = try #require(try await rig.store.clips(overlapping: interval).first)
        try fakeOgg("damaged").write(to: clip.fileURL)
        let damaged = try await rig.store.verify(clip)
        try #require(!damaged)
        try folder.savedWindow("2026-10-01", startMs: milliseconds(start), endMs: milliseconds("2026-10-01T10:00:00-05:00"),
                               file: "0800-1000.recheck-1791000000.ogg", audio: fakeOgg("different"))
        let again = try await rig.store.importFolder(at: folder.root)
        #expect(again.problems.contains(HistoryProblem(.audioConflict, day: "2026-10-01")))
        #expect(try await rig.store.verify(clip))
        #expect(try Data(contentsOf: clip.fileURL) == fakeOgg("one"))
    }

    @Test func verificationChecksTheFileThatWouldBePlayed() async throws {
        let rig = StoreRig()
        let folder = try rig.export()
        _ = try await rig.store.importFolder(at: folder.root)
        let start = try #require(HistoryTime.parse("2026-10-01T08:30:00-05:00"))
        var clip = try #require(try await rig.store.clips(overlapping: DateInterval(start: start, duration: 60)).first)
        try #require(try await rig.store.verify(clip))
        clip.fileURL = rig.temp.url.appendingPathComponent("other.ogg")
        try fakeOgg("other").write(to: clip.fileURL)
        let accepted = try await rig.store.verify(clip)
        #expect(!accepted)
    }

    @Test func aLinkIsNotAnExportRoot() throws {
        let rig = StoreRig()
        let folder = try rig.export()
        let link = rig.temp.url.appendingPathComponent("alias", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: folder.root)
        #expect(throws: HistoryFolderError.notAFolder) { _ = try LimitlessExportFolder(root: link) }
    }

    @Test func aDayThatStartsAtOneEndsAtTheNextMidnight() throws {
        let zone = try #require(TimeZone(identifier: "America/Havana"))
        let sunday = try #require(HistoryTime.interval(ofDay: "2026-03-08", in: zone))
        let monday = try #require(HistoryTime.interval(ofDay: "2026-03-09", in: zone))
        #expect(sunday.end == monday.start)
        #expect(sunday.duration == 23 * 3600)
    }

    @Test func aRejectedDayWithNoClipsDoesNotCountAsSaved() async throws {
        let rig = StoreRig()
        let folder = ExportFixture(in: rig.temp)
        try folder.lifelogDay("2026-10-01", pages: [[]])
        try folder.write(Data("{}".utf8), kind: "lifelogs", day: "2026-10-01", name: "page-0001.json")
        let report = try await rig.store.importFolder(at: folder.root)
        #expect(report.state == .partial)
        #expect(report.daysRead == 1)
        #expect(report.daysSaved == 0)
    }

    @Test func anInvalidSearchPhraseLeavesTheStoreReadable() async throws {
        let rig = StoreRig()
        let folder = try rig.export()
        _ = try await rig.store.importFolder(at: folder.root)
        #expect(try await rig.store.search(phrase: "...").isEmpty)
        #expect(try await rig.store.search(phrase: "purple\u{0}kite").isEmpty)
        #expect(try await rig.store.search(phrase: "purple kite").count == 1)
    }

    @Test func bothCompletedZonesStillExcludeSupersededRowsAfterReopening() async throws {
        let rig = StoreRig()
        let day = "2026-10-01"
        let first = ExportFixture(in: rig.temp, name: "utc")
        let second = ExportFixture(in: rig.temp, name: "chicago")
        try first.lifelogDay(day, pages: [[]], timezone: "UTC")
        try second.lifelogDay(day, pages: [[]], timezone: "America/Chicago")
        _ = try await rig.store.importFolder(at: first.root)
        _ = try await rig.store.importFolder(at: second.root)
        await rig.store.close()
        let old = ExportFixture(in: rig.temp, name: "old")
        try old.lifelogDay(day, pages: [[
            lifelog("early", start: "2026-10-01T00:00:00Z", end: "2026-10-01T00:10:00Z", title: "UTC"),
            lifelog("late", start: "2026-10-02T04:59:00Z", end: "2026-10-02T05:00:00Z", title: "Chicago"),
            lifelog("outside", start: "2026-10-02T05:00:00Z", end: "2026-10-02T05:01:00Z", title: "Outside"),
        ]], complete: false)
        let report = try await rig.store.importFolder(at: old.root)
        #expect(report.entriesAdded == 1)
        #expect(try await rig.store.counts().entries == 1)
        #expect(try await rig.store.search(phrase: "outside").count == 1)
    }

    @Test func aFailedRestartKeepsTheOriginalAudioOutOfTheNewVault() async throws {
        let rig = StoreRig()
        let folder = try rig.export()
        _ = try await rig.store.importFolder(at: folder.root)
        try await rig.store.executeForTests("PRAGMA user_version = 2")
        await rig.store.close()
        let fault = Fault(step: "history.create", at: 1)
        await rig.store.setCheckpoint { try fault.check($0) }
        await #expect(throws: InjectedStop.self) { try await rig.store.open() }
        let file = try #require(await rig.store.setAside.first)
        let saved = rig.store.directory.appendingPathComponent(file).deletingPathExtension().appendingPathExtension("audio")
        let digest = HistoryDigest.hex(fakeOgg("one"))
        await rig.store.setCheckpoint { _ in }
        try await rig.store.open()
        #expect(try await rig.store.counts().clips == 0)
        #expect(try Data(contentsOf: saved.appendingPathComponent(digest + ".ogg")) == fakeOgg("one"))
        #expect(try await rig.store.importFolder(at: folder.root).clipsAdded == 1)
    }

    /// A day whose files are damaged in a later export leaves what was imported before untouched.
    @Test func aRejectedDayKeepsEarlierGoodHistory() async throws {
        let rig = StoreRig()
        let export = try rig.export()
        _ = try await rig.store.importFolder(at: export.root)
        let page = export.root.appendingPathComponent("lifelogs/2026-10-02/page-0001.json")
        try Data("{\"tampered\": true}".utf8).write(to: page)
        let report = try await rig.store.importFolder(at: export.root)
        #expect(report.state == .partial)
        #expect(report.problems.contains(HistoryProblem(.pageHashMismatch, day: "2026-10-02")))
        #expect(try await rig.store.entries(onDay: "2026-10-02", timeZone: chicago).map(\.title) == ["Morning walk"])
    }

    /// A failure while saving day two stops the import; day one is kept, and importing again finishes the
    /// job with nothing twice.
    @Test func aStoppedImportKeepsSavedDaysAndARetryFinishesWithoutDuplicates() async throws {
        let rig = StoreRig()
        let export = try rig.export()
        let fault = Fault(step: "history.day.commit", at: 2)
        await rig.store.setCheckpoint { try fault.check($0) }
        let stopped = try await rig.store.importFolder(at: export.root)
        #expect(stopped.state == .stopped)
        #expect(stopped.stopReason == .unavailable)
        #expect(stopped.daysSaved == 1)
        #expect(stopped.problems.contains(HistoryProblem(.dayNotSaved, day: "2026-10-02")))
        #expect(try await rig.store.entries(onDay: "2026-10-01", timeZone: chicago).count == 3)
        #expect(try await rig.store.entries(onDay: "2026-10-02", timeZone: chicago).isEmpty)

        await rig.store.setCheckpoint { _ in }
        let retry = try await rig.store.importFolder(at: export.root)
        #expect(retry.state == .complete)
        #expect(retry.entriesAdded == 2)
        #expect(retry.entriesUnchanged == 3)

        let clean = StoreRig()
        _ = try await clean.store.importFolder(at: try clean.export().root)
        let (a, b) = (try await rig.store.counts(), try await clean.store.counts())
        #expect(a.entries == b.entries && a.segments == b.segments && a.clips == b.clips)
        #expect(try await rig.store.search(phrase: "synthetic").count == (try await clean.store.search(phrase: "synthetic").count))
    }

    /// The app stopped before the import's record was finished: after reopening, it reads as interrupted, and
    /// everything saved before is there.
    @Test func anImportTheAppStoppedDuringReadsAsInterruptedAfterReopening() async throws {
        let rig = StoreRig()
        let export = try rig.export()
        let fault = Fault(step: "history.import.finish", at: 1)
        await rig.store.setCheckpoint { try fault.check($0) }
        _ = try await rig.store.importFolder(at: export.root)
        await rig.store.close()
        await rig.store.setCheckpoint { _ in }
        let reopened = LimitlessHistoryStore(support: rig.support)
        let records = try await reopened.imports()
        #expect(records.map(\.state) == [.interrupted])
        let interrupted = try #require(records.first)
        #expect(HistoryImportSummary(report: interrupted).counts.isEmpty)
        #expect(try await reopened.counts().entries == 5)
        #expect(try await reopened.entries(onDay: "2026-10-01", timeZone: chicago).count == 3)
        #expect(try await reopened.clips(overlapping: DateInterval(start: try #require(HistoryTime.parse("2026-10-01T08:30:00-05:00")),
                                                                    duration: 60)).count == 1)
    }

    @Test func aDamagedDatabaseIsSetAsideNotDeleted() async throws {
        let rig = StoreRig()
        try await rig.store.open()
        await rig.store.close()
        let file = rig.store.directory.appendingPathComponent(LimitlessHistoryStore.fileName)
        try Data(repeating: 0x5A, count: 8192).write(to: file)
        let store = LimitlessHistoryStore(support: rig.support)
        try await store.open()
        #expect(await store.setAside.count == 1)
        let names = try FileManager.default.contentsOfDirectory(atPath: rig.store.directory.path)
        #expect(names.contains { $0.hasPrefix("history-set-aside-") })
        #expect(try await store.counts().entries == 0)
        _ = try await store.importFolder(at: try rig.export().root)
        #expect(try await store.counts().entries == 5)
    }

    @Test func theHistoryFolderIsOutOfTheDeviceBackupUnlessChosen() async throws {
        let excluded = StoreRig()
        try await excluded.store.open()
        #expect(try excluded.store.directory.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true)
        let included = StoreRig(includeInBackup: true)
        try await included.store.open()
        #expect(try included.store.directory.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == false)
    }

    @Test func replayingAnAlreadySelectedRecheckDoesNotReportAConflict() async throws {
        let rig = StoreRig()
        let folder = try rig.export()
        let start = "2026-10-01T08:00:00-05:00"
        let interval = DateInterval(start: try #require(HistoryTime.parse(start)), duration: 600)
        let latest = fakeOgg("latest")
        try folder.savedWindow("2026-10-01", startMs: milliseconds(start), endMs: milliseconds("2026-10-01T10:00:00-05:00"),
                               file: "0800-1000.recheck-1791000000.ogg", audio: latest)
        let first = try await rig.store.importFolder(at: folder.root)
        try #require(first.state == .complete && first.clipsAdded == 1)
        let clip = try #require(try await rig.store.clips(overlapping: interval).first)
        try #require(try Data(contentsOf: clip.fileURL) == latest)
        await rig.store.close()
        let again = try await rig.store.importFolder(at: folder.root)
        #expect(again.state == .complete)
        #expect(!again.problems.contains { $0.kind == .audioConflict })
        #expect(again.clipsAdded == 0 && again.clipsUnchanged == 1)
        #expect(try Data(contentsOf: clip.fileURL) == latest)
    }

    @Test func theHistoryFolderCannotBeImportedUnderAnotherCapitalization() async throws {
        let rig = StoreRig()
        try await rig.store.open()
        let alias = rig.support.appendingPathComponent(LimitlessHistoryStore.folderName.lowercased(), isDirectory: true)
        if FileManager.default.fileExists(atPath: alias.path) {
            await #expect(throws: HistoryStoreError.folderInsideHistory) { _ = try await rig.store.importFolder(at: alias) }
        } else {
            // On a case-sensitive volume the alternate spelling refers to a missing directory.
            await #expect(throws: HistoryFolderError.notAFolder) { _ = try await rig.store.importFolder(at: alias) }
        }
        #expect(try await rig.store.imports().isEmpty)
    }

    @Test(arguments: [false, true])
    func replayingAVerifiedFallbackKeepsTheSameReport(damaged: Bool) async throws {
        let rig = StoreRig()
        let folder = try rig.export()
        let day = "2026-10-01", start = "2026-10-01T08:00:00-05:00"
        let file = "0800-1000.recheck-1791000000.ogg"
        let record = folder.savedRecord(startMs: milliseconds(start), endMs: milliseconds("2026-10-01T10:00:00-05:00"),
                                        file: file, audio: fakeOgg("newer"))
        try folder.windowRecords(day, [record])
        if damaged { try folder.write(fakeOgg("wrong"), kind: "audio", day: day, name: file) }
        let first = try await rig.store.importFolder(at: folder.root)
        try #require(first.state == .complete && first.clipsAdded == 1)
        await rig.store.close()
        let again = try await rig.store.importFolder(at: folder.root)
        #expect(again.state == first.state)
        #expect(again.problems == first.problems)
        #expect(again.clipsUnchanged == 1 && again.clipsAdded == 0)
        let interval = DateInterval(start: try #require(HistoryTime.parse(start)), duration: 600)
        let clip = try #require(try await rig.store.clips(overlapping: interval).first)
        #expect(try Data(contentsOf: clip.fileURL) == fakeOgg("one"))
    }

    @Test(arguments: [false, true])
    func aFailedRecheckCannotBorrowAudioFromAnotherWindow(damaged: Bool) async throws {
        let rig = StoreRig()
        let folder = try rig.export()
        let day = "2026-10-01", start = "2026-10-01T08:00:00-05:00"
        let middle = milliseconds("2026-10-01T10:00:00-05:00")
        let file = "0800-1000.recheck-1791000000.ogg"
        let shared = fakeOgg("shared")
        try folder.windowRecords(day, [folder.savedRecord(startMs: milliseconds(start), endMs: middle,
                                                         file: file, audio: shared)])
        if damaged { try folder.write(fakeOgg("wrong"), kind: "audio", day: day, name: file) }
        // Only the later window supplies these bytes on the first import.
        try folder.savedWindow(day, startMs: middle, endMs: milliseconds("2026-10-01T12:00:00-05:00"),
                               file: "1000-1200.ogg", audio: shared)
        let first = try await rig.store.importFolder(at: folder.root)
        try #require(first.state == .complete && first.clipsAdded == 2)
        let span = DateInterval(start: try #require(HistoryTime.parse(start)), duration: 4 * 3600)
        let clips = try await rig.store.clips(overlapping: span)
        try #require(clips.map(\.digest) == [HistoryDigest.hex(fakeOgg("one")), HistoryDigest.hex(shared)])
        await rig.store.close()

        let replay = try await rig.store.importFolder(at: folder.root)
        #expect(replay.state == first.state)
        #expect(replay.problems == first.problems)
        #expect(replay.clipsUnchanged == 2 && replay.clipsAdded == 0)

        // Once the earlier window's own recheck verifies, the conflict is genuine.
        try folder.write(shared, kind: "audio", day: day, name: file)
        let fixed = try await rig.store.importFolder(at: folder.root)
        #expect(fixed.problems.contains(HistoryProblem(.audioConflict, day: day)))
        #expect(try await rig.store.clips(overlapping: span) == clips)
        #expect(try Data(contentsOf: clips[0].fileURL) == fakeOgg("one"))
        #expect(try Data(contentsOf: clips[1].fileURL) == shared)
    }

    @Test func onlySelectedLifelogsCountAsTruncated() throws {
        let rig = StoreRig()
        let folder = ExportFixture(in: rig.temp)
        let day = "2026-10-01"
        func copy(_ id: String, _ title: String, _ hour: String) -> [String: Any] {
            lifelog(id, start: "2026-10-01T09:00:00Z", end: "2026-10-01T09:01:00Z",
                    title: title, updatedAt: "2026-10-01T\(hour):00:00Z")
        }
        try folder.lifelogDay(day, pages: [
            [copy("a", "large", "10"), copy("b", "good", "11"), copy("c", "tiny", "10")],
            [copy("a", "best", "11"), copy("b", "older", "10"), copy("c", "latest", "11")],
        ])
        var limits = HistoryLimits()
        limits.maximumTitleBytes = 4
        let batch = try LimitlessExportFolder(root: folder.root, limits: limits).readDay(day)
        #expect(batch.entries.map(\.title) == ["best", "good", "late"])
        #expect(batch.problems == [HistoryProblem(.lifelogTruncated, day: day, count: 1)])
    }

    @Test func aNestedExportRespectsTheHistoryFoldersOnDiskSpelling() async throws {
        let rig = StoreRig()
        let files = FileManager.default
        let lower = rig.support.appendingPathComponent(LimitlessHistoryStore.folderName.lowercased(), isDirectory: true)
        let nested = lower.appendingPathComponent("audio", isDirectory: true)
        try files.createDirectory(at: nested.appendingPathComponent("lifelogs"), withIntermediateDirectories: true)
        let aliasesHistory = files.fileExists(atPath: rig.store.directory.path)
        try await rig.store.open()
        if aliasesHistory {
            await #expect(throws: HistoryStoreError.folderInsideHistory) { _ = try await rig.store.importFolder(at: nested) }
            #expect(try await rig.store.imports().isEmpty)
        } else {
            // On a case-sensitive volume this export lives in a separate sibling folder.
            _ = try await rig.store.importFolder(at: nested)
            #expect(try await rig.store.imports().count == 1)
        }
    }

    @Test func aFolderInsideTheHistoryIsRefused() async throws {
        let rig = StoreRig()
        try await rig.store.open()
        let nested = rig.store.directory.appendingPathComponent("audio")
        try FileManager.default.createDirectory(at: nested.appendingPathComponent("lifelogs"), withIntermediateDirectories: true)
        await #expect(throws: HistoryStoreError.folderInsideHistory) { _ = try await rig.store.importFolder(at: nested) }
    }

    /// Importing never changes the export folder.
    @Test func importingNeverChangesTheExportFolder() async throws {
        let rig = StoreRig()
        let export = try rig.export()
        let before = try export.snapshot()
        _ = try await rig.store.importFolder(at: export.root)
        _ = try await rig.store.importFolder(at: export.root)
        #expect(try export.snapshot() == before)
    }

    /// The history never answers for a recording ID, and every result is a source the shared check keeps on
    /// the iPhone: allowed on device, left out of anything leaving, whatever the marks say.
    @Test func resultsAreUsableOnDeviceAndRefusedOffPhone() async throws {
        let rig = StoreRig()
        _ = try await rig.store.importFolder(at: try rig.export().root)
        #expect(try await rig.store.entry(id: "dev:1:e1:10:0") == nil)
        #expect(try await rig.store.entry(id: ImportedHistorySource.prefix + "zz") == nil)
        let hits = try await rig.store.search(phrase: "synthetic")
        #expect(!hits.isEmpty)
        let items = hits.map { $0.sourced($0.segmentHash) }
        let permissive = FixedPrivacyMarks(privateIDs: [])
        let local = await SourceCheck.filter(items, marks: permissive, destination: .onDevice)
        #expect(local.allowed.count == items.count)
        #expect(local.importedSources == Set(hits.map(\.entryID)))
        let leaving = await SourceCheck.filter(items, marks: permissive, destination: .offPhone)
        #expect(leaving.allowed.isEmpty)
        #expect(leaving.leftOut == items.count)
        #expect(SourceCheck.textSources(of: items).isRecordingsContainingImported)
    }
}

private extension TextSources {
    var isRecordingsContainingImported: Bool { ImportedHistorySource.mustStayOnDevice(self) }
}
#endif
