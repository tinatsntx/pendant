import Foundation
import PendantModels
import Testing
@testable import PendantHistory

// The export folder reader on synthetic folders: complete, incomplete and damaged days, links, limits and
// the audio records. These run on Linux and macOS, and never write to the export folder.

private func kinds(_ batch: HistoryDayBatch) -> [HistoryProblem.Kind] { batch.problems.map(\.kind) }

@Suite struct HistoryReaderTests {
    @Test func aCompleteDayIsReadInPageOrderWithNestedContents() throws {
        let temp = TemporaryFolder()
        let export = try standardExport(in: temp)
        let folder = try LimitlessExportFolder(root: export.root)
        #expect(try folder.dayNames().days == ["2026-10-01", "2026-10-02", "2026-10-03"])
        let day = folder.readDay("2026-10-01")
        #expect(day.state == .complete)
        #expect(day.timeZone == "America/Chicago")
        #expect(day.problems.isEmpty)
        #expect(day.entries.map(\.title) == ["Synthetic standup", "Lunch order", "Late call"])
        #expect(day.entries.allSatisfy { $0.complete && ImportedHistorySource.isWellFormed($0.id) })
        let standup = day.entries[0]
        #expect(standup.id == HistoryIdentifiers.entryID(lifelogID: "ll-a"))
        #expect(standup.segments.map(\.kind) == [.title, .heading1, .heading2, .blockquote, .blockquote])
        #expect(standup.segments.map(\.ordinal) == [0, 1, 2, 3, 4])
        #expect(standup.segments.map(\.depth) == [0, 0, 0, 1, 1])
        #expect(standup.segments[3].speaker == "Speaker A")
        #expect(standup.segments[3].text == "The purple kite flew over the synthetic harbour.")
        #expect(standup.segments[3].start == HistoryTime.parse("2026-10-01T09:01:00-05:00"))
        #expect(standup.start == HistoryTime.parse("2026-10-01T09:00:00-05:00"))
        // No contents: the Markdown is the text.
        #expect(day.entries[1].segments.map(\.kind) == [.title, .markdown])
        #expect(day.entries[1].segments[1].text.contains("Synthetic noodles"))
        // Audio: one saved window, one empty.
        #expect(day.windows.count == 1)
        #expect(day.windows[0].candidates.map(\.fileName) == ["0800-1000.ogg"])
        #expect(day.emptyWindows == 1)
    }

    @Test func todayWithoutAManifestIsIncomplete() throws {
        let temp = TemporaryFolder()
        let export = try standardExport(in: temp)
        let day = try LimitlessExportFolder(root: export.root).readDay("2026-10-03")
        #expect(day.state == .incomplete)
        #expect(day.timeZone == nil)
        #expect(day.entries.count == 1)
        #expect(day.entries.allSatisfy { !$0.complete })
        #expect(kinds(day) == [.dayIncomplete])
    }

    @Test func aDayTheExporterStoppedPartwayIsTruncated() throws {
        let temp = TemporaryFolder()
        let export = ExportFixture(in: temp)
        try export.lifelogDay("2026-10-05", pages: [[lifelog("t1", start: "2026-10-05T09:00:00Z", end: "2026-10-05T09:01:00Z")]],
                              complete: false, lastCursor: "more")
        let day = try LimitlessExportFolder(root: export.root).readDay("2026-10-05")
        #expect(day.state == .truncated)
        #expect(day.entries.count == 1)
        #expect(kinds(day) == [.dayTruncated])
    }

    @Test func aPageThatDoesNotMatchItsManifestRejectsTheWholeDay() throws {
        let temp = TemporaryFolder()
        let export = try standardExport(in: temp)
        // Same length, one byte changed.
        let page = export.root.appendingPathComponent("lifelogs/2026-10-01/page-0002.json")
        var bytes = try Data(contentsOf: page)
        let index = try #require(bytes.firstIndex(of: UInt8(ascii: "L")))
        bytes[index] = UInt8(ascii: "M")
        try bytes.write(to: page)
        let day = try LimitlessExportFolder(root: export.root).readDay("2026-10-01")
        #expect(day.state == .rejected)
        #expect(day.entries.isEmpty)
        #expect(kinds(day).contains(.pageHashMismatch))
        // Its audio is still read: the windows have their own records.
        #expect(day.windows.count == 1)
    }

    @Test func manifestContradictionsRejectTheDay() throws {
        func rejected(_ change: (ExportFixture, URL) throws -> Void) throws -> [HistoryProblem.Kind] {
            let temp = TemporaryFolder()
            let export = ExportFixture(in: temp)
            try export.lifelogDay("2026-10-01", pages: [
                [lifelog("a", start: "2026-10-01T09:00:00Z", end: "2026-10-01T09:01:00Z")],
                [lifelog("b", start: "2026-10-01T10:00:00Z", end: "2026-10-01T10:01:00Z")],
            ])
            try change(export, export.root.appendingPathComponent("lifelogs/2026-10-01"))
            let day = try LimitlessExportFolder(root: export.root).readDay("2026-10-01")
            #expect(day.state == .rejected)
            #expect(day.entries.isEmpty)
            return kinds(day)
        }
        func editManifest(_ folder: URL, _ edit: (inout [String: Any]) -> Void) throws {
            let url = folder.appendingPathComponent("_complete.json")
            var object = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
            edit(&object)
            try JSONSerialization.data(withJSONObject: object).write(to: url)
        }
        #expect(try rejected { _, folder in try FileManager.default.removeItem(at: folder.appendingPathComponent("page-0002.json")) }
                .contains(.pageMissing))
        #expect(try rejected { _, folder in try Data("{}".utf8).write(to: folder.appendingPathComponent("page-0003.json")) }
                .contains(.pageUnexpected))
        #expect(try rejected { _, folder in try editManifest(folder) { $0["day"] = "2026-10-02" } }.contains(.manifestDisagrees))
        #expect(try rejected { _, folder in try editManifest(folder) { $0["lifelogs"] = 3 } }.contains(.countMismatch))
        #expect(try rejected { _, folder in
            try editManifest(folder) { object in
                var pages = object["pages"] as! [[String: Any]]
                pages.swapAt(0, 1)
                object["pages"] = pages
            }
        }.contains(.manifestDisagrees))
        #expect(try rejected { _, folder in try Data("not json".utf8).write(to: folder.appendingPathComponent("_complete.json")) }
                .contains(.manifestUnreadable))
    }

    @Test func aBrokenCursorChainRejectsTheDay() throws {
        let temp = TemporaryFolder()
        let export = ExportFixture(in: temp)
        let folder = export.dayFolder("lifelogs", "2026-10-01")
        // Two pages without a manifest, the first claiming to be the last.
        for (index, id) in ["a", "b"].enumerated() {
            let body: [String: Any] = ["data": ["lifelogs": [lifelog(id, start: "2026-10-01T09:00:00Z", end: "2026-10-01T09:01:00Z")]],
                                       "meta": ["lifelogs": ["nextCursor": NSNull(), "count": 1]]]
            try JSONSerialization.data(withJSONObject: body).write(to: folder.appendingPathComponent(LimitlessExportFolder.pageName(index + 1)))
        }
        let day = try LimitlessExportFolder(root: export.root).readDay("2026-10-01")
        #expect(day.state == .rejected)
        #expect(kinds(day).contains(.pageChainBroken))
    }

    @Test func aGapInPagesWithoutAManifestRejectsTheDay() throws {
        let temp = TemporaryFolder()
        let export = ExportFixture(in: temp)
        try export.lifelogDay("2026-10-03", pages: [[lifelog("a", start: "2026-10-03T09:00:00Z", end: "2026-10-03T09:01:00Z")],
                                                    [lifelog("b", start: "2026-10-03T10:00:00Z", end: "2026-10-03T10:01:00Z")]],
                              complete: false)
        let folder = export.root.appendingPathComponent("lifelogs/2026-10-03")
        try FileManager.default.moveItem(at: folder.appendingPathComponent("page-0002.json"), to: folder.appendingPathComponent("page-0003.json"))
        let day = try LimitlessExportFolder(root: export.root).readDay("2026-10-03")
        #expect(day.state == .rejected)
        #expect(kinds(day).contains(.pageMissing))
    }

    @Test func unreadableOrOversizedPagesAreRefused() throws {
        let temp = TemporaryFolder()
        let export = ExportFixture(in: temp)
        try export.lifelogDay("2026-10-03", pages: [[lifelog("a", start: "2026-10-03T09:00:00Z", end: "2026-10-03T09:01:00Z")]],
                              complete: false)
        try Data("{\"data\": {\"lifelogs\": [".utf8).write(to: export.root.appendingPathComponent("lifelogs/2026-10-03/page-0001.json"))
        #expect(kinds(try LimitlessExportFolder(root: export.root).readDay("2026-10-03")).contains(.pageUnreadable))

        let deep = "{\"data\": {\"lifelogs\": [" + String(repeating: "[", count: 200) + String(repeating: "]", count: 200) + "]}}"
        try Data(deep.utf8).write(to: export.root.appendingPathComponent("lifelogs/2026-10-03/page-0001.json"))
        #expect(kinds(try LimitlessExportFolder(root: export.root).readDay("2026-10-03")).contains(.pageUnreadable))

        try export.lifelogDay("2026-10-04", pages: [[lifelog("b", start: "2026-10-04T09:00:00Z", end: "2026-10-04T09:01:00Z",
                                                             title: String(repeating: "synthetic ", count: 200))]])
        var limits = HistoryLimits()
        limits.maximumPageBytes = 512
        let small = try LimitlessExportFolder(root: export.root, limits: limits).readDay("2026-10-04")
        #expect(small.state == .rejected)
        #expect(kinds(small).contains(.pageTooLarge))
    }

    @Test func unusableLifelogsAreSkippedAndCounted() throws {
        let temp = TemporaryFolder()
        let export = ExportFixture(in: temp)
        try export.lifelogDay("2026-10-01", pages: [[
            lifelog("good", start: "2026-10-01T09:00:00Z", end: "2026-10-01T09:01:00Z", title: "Kept"),
            ["startTime": "2026-10-01T09:00:00Z", "endTime": "2026-10-01T09:01:00Z"],
            lifelog("naive", start: "2026-10-01T09:00:00", end: "2026-10-01T09:01:00"),
            lifelog("backwards", start: "2026-10-01T09:00:00Z", end: "2026-10-01T08:00:00Z"),
            lifelog("forever", start: "2026-10-01T09:00:00Z", end: "2026-10-05T09:00:00Z"),
            ["id": 42, "startTime": "2026-10-01T09:00:00Z", "endTime": "2026-10-01T09:01:00Z"],
            ["id": "odd-title", "title": 7, "startTime": "2026-10-01T09:00:00Z", "endTime": "2026-10-01T09:01:00Z"],
        ]])
        let day = try LimitlessExportFolder(root: export.root).readDay("2026-10-01")
        #expect(day.state == .complete)
        #expect(day.entries.map(\.title) == ["Kept", ""])
        #expect(day.problems == [HistoryProblem(.lifelogUnusable, day: "2026-10-01", count: 5)])
    }

    @Test func aLifelogListedTwiceInADayIsKeptOnce() throws {
        let temp = TemporaryFolder()
        let export = ExportFixture(in: temp)
        try export.lifelogDay("2026-10-01", pages: [
            [lifelog("same", start: "2026-10-01T09:00:00Z", end: "2026-10-01T09:01:00Z", title: "First read")],
            [lifelog("same", start: "2026-10-01T09:00:00Z", end: "2026-10-01T09:01:00Z", title: "Second read")],
        ])
        let day = try LimitlessExportFolder(root: export.root).readDay("2026-10-01")
        #expect(day.entries.map(\.title) == ["Second read"])
    }

    @Test func duplicateLifelogsKeepTheNewestKnownUpdateInTheirFirstPosition() throws {
        let temp = TemporaryFolder()
        let export = ExportFixture(in: temp)
        let older = "2026-10-01T11:00:00Z", newer = "2026-10-01T12:00:00Z"
        func copy(_ id: String, _ title: String, _ updated: String?) -> [String: Any] {
            lifelog(id, start: "2026-10-01T09:00:00Z", end: "2026-10-01T09:01:00Z",
                    title: title, updatedAt: updated)
        }
        try export.lifelogDay("2026-10-01", pages: [
            [copy("a", "Newest", newer), copy("b", "Dated", older),
             copy("c", "Undated", nil), copy("d", "First", newer)],
            [copy("d", "Tie", newer), copy("c", "Updated", newer),
             copy("b", "Missing", nil), copy("a", "Old", older)],
        ])
        let day = try LimitlessExportFolder(root: export.root).readDay("2026-10-01")
        #expect(day.state == .complete)
        #expect(day.entries.map(\.title) == ["Newest", "Dated", "Updated", "Tie"])
    }

    @Test func linksAreNeverFollowed() throws {
        let temp = TemporaryFolder()
        let export = try standardExport(in: temp)
        let outside = TemporaryFolder()
        let elsewhere = ExportFixture(in: outside)
        try elsewhere.lifelogDay("2026-10-09", pages: [[lifelog("x", start: "2026-10-09T09:00:00Z", end: "2026-10-09T09:01:00Z")]])
        // A day folder that is a link.
        try FileManager.default.createSymbolicLink(at: export.root.appendingPathComponent("lifelogs/2026-10-09"),
                                                   withDestinationURL: elsewhere.root.appendingPathComponent("lifelogs/2026-10-09"))
        let folder = try LimitlessExportFolder(root: export.root)
        let listing = try folder.dayNames()
        #expect(!listing.days.contains("2026-10-09"))
        #expect(listing.problems.contains { $0.kind == .linkNotFollowed })
        #expect(folder.readDay("2026-10-09").entries.isEmpty)
        // A page that is a link.
        let page = export.root.appendingPathComponent("lifelogs/2026-10-02/page-0001.json")
        let copy = outside.url.appendingPathComponent("page.json")
        try FileManager.default.moveItem(at: page, to: copy)
        try FileManager.default.createSymbolicLink(at: page, withDestinationURL: copy)
        let day = folder.readDay("2026-10-02")
        #expect(day.state == .rejected)
        #expect(kinds(day).contains(.linkNotFollowed))
        // An audio file that is a link is not opened.
        let audio = export.root.appendingPathComponent("audio/2026-10-01/0800-1000.ogg")
        let audioCopy = outside.url.appendingPathComponent("audio.ogg")
        try FileManager.default.moveItem(at: audio, to: audioCopy)
        try FileManager.default.createSymbolicLink(at: audio, withDestinationURL: audioCopy)
        #expect(throws: HistoryFileFailure.link) { _ = try folder.openAudio(day: "2026-10-01", fileName: "0800-1000.ogg") }
    }

    @Test func foldersThatAreNotExportsAreRefused() throws {
        let temp = TemporaryFolder()
        #expect(throws: HistoryFolderError.notAnExport) { _ = try LimitlessExportFolder(root: temp.url) }
        let file = temp.url.appendingPathComponent("file.txt")
        try Data("synthetic".utf8).write(to: file)
        #expect(throws: HistoryFolderError.notAFolder) { _ = try LimitlessExportFolder(root: file) }
        #expect(throws: HistoryFolderError.notAFolder) { _ = try LimitlessExportFolder(root: temp.url.appendingPathComponent("missing")) }
    }

    @Test func tooManyDaysIsRefusedBeforeAnyDayIsRead() throws {
        let temp = TemporaryFolder()
        let export = try standardExport(in: temp)
        var limits = HistoryLimits()
        limits.maximumDays = 2
        #expect(throws: HistoryFolderError.tooManyDays) { _ = try LimitlessExportFolder(root: export.root, limits: limits).dayNames() }
    }

    @Test func audioRecordsSavedRechecksEmptyTornAndUnrecorded() throws {
        let temp = TemporaryFolder()
        let export = ExportFixture(in: temp)
        let day = "2026-10-01"
        let start = milliseconds("2026-10-01T00:00:00-05:00"), hour: Int64 = 3_600_000
        let first = fakeOgg("first"), recheck = fakeOgg("recheck")
        try export.write(first, kind: "audio", day: day, name: "0000-0200.ogg")
        try export.write(recheck, kind: "audio", day: day, name: "0000-0200.recheck-1790900000.ogg")
        try export.write(fakeOgg("stray"), kind: "audio", day: day, name: "0400-0600.ogg")
        try export.write(Data("partial".utf8), kind: "audio", day: day, name: "0600-0800.ogg.part")
        try export.windowRecords(day, [
            export.savedRecord(startMs: start, endMs: start + 2 * hour, file: "0000-0200.ogg", audio: first),
            export.emptyRecord(startMs: start + 2 * hour, endMs: start + 4 * hour),
            export.savedRecord(startMs: start, endMs: start + 2 * hour, file: "0000-0200.recheck-1790900000.ogg", audio: recheck),
            // Longer than the exporter's two-hour window.
            export.savedRecord(startMs: start, endMs: start + 3 * hour, file: "0000-0300.ogg", audio: first),
            // A file name the exporter never writes.
            export.savedRecord(startMs: start + 8 * hour, endMs: start + 10 * hour, file: "../escape.ogg", audio: first),
            #"{"start_ms": 1, "end_ms": 2, "status": "sav"#,
        ])
        let batch = try LimitlessExportFolder(root: export.root).readDay(day)
        #expect(batch.windows.count == 1)
        // Newest record first.
        #expect(batch.windows[0].candidates.map(\.fileName) == ["0000-0200.recheck-1790900000.ogg", "0000-0200.ogg"])
        #expect(batch.emptyWindows == 1)
        #expect(batch.problems.contains(HistoryProblem(.windowLineUnreadable, day: day, count: 1)))
        #expect(batch.problems.contains(HistoryProblem(.windowRecordInvalid, day: day, count: 2)))
        #expect(batch.problems.contains(HistoryProblem(.audioUnrecorded, day: day, count: 1)))
        #expect(batch.state == .absent)
    }

    /// Reading every day changes nothing in the export folder.
    @Test func readingNeverChangesTheFolder() throws {
        let temp = TemporaryFolder()
        let export = try standardExport(in: temp)
        let before = try export.snapshot()
        let folder = try LimitlessExportFolder(root: export.root)
        for day in try folder.dayNames().days { _ = folder.readDay(day) }
        #expect(try export.snapshot() == before)
    }
}
