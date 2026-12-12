import Foundation
import PendantModels
import Testing
@testable import PendantHistory

// The pieces of the export format, on synthetic input. These run on Linux and macOS.

@Suite struct HistoryDigestTests {
    @Test func standardVectors() {
        #expect(HistoryDigest.hex(Data()) == "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
        #expect(HistoryDigest.hex("abc") == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        #expect(HistoryDigest.hex("abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq")
                == "248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1")
    }

    @Test func piecesGiveTheSameDigestAsOneRead() {
        let data = Data((0..<200_003).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ 7) })
        var digest = HistoryDigest()
        var start = 0
        for size in [1, 63, 64, 65, 1000, 4096, 70_000] where start < data.count {
            let end = min(data.count, start + size)
            digest.update(data.subdata(in: start..<end))
            start = end
        }
        digest.update(data.subdata(in: start..<data.count))
        #expect(digest.hex() == HistoryDigest.hex(data))
    }
}

@Suite struct HistoryTimeTests {
    @Test func offsetsFractionsAndZulu() {
        #expect(HistoryTime.parse("2026-10-01T09:00:00-05:00")?.timeIntervalSince1970 == 1_790_863_200)
        #expect(HistoryTime.parse("2026-10-01T09:00:00.250Z")?.timeIntervalSince1970 == 1_790_845_200.25)
        #expect(HistoryTime.parse("2026-10-01T09:00:00+0530")?.timeIntervalSince1970 == 1_790_825_400)
        #expect(HistoryTime.parse("2026-10-02T00:30:00-05:00")?.timeIntervalSince1970 == 1_790_919_000)
    }

    @Test func refusesAmbiguousOrImpossibleTimes() {
        for text in ["2026-10-01T09:00:00", "2026-10-01 09:00", "2026-02-29T09:00:00Z", "2026-10-01T24:00:00Z",
                     "2026-10-01T09:60:00Z", "2026-13-01T09:00:00Z", "2026-10-01T09:00:00+19:00", "2026-10-01T09:00:00.Z",
                     "2026-10-01T09:00:00Zjunk", "", "not a time"] {
            #expect(HistoryTime.parse(text) == nil, "\(text)")
        }
        #expect(HistoryTime.parse("2028-02-29T09:00:00Z") != nil)
    }

    @Test func dayNamesAndTheirIntervals() throws {
        #expect(HistoryTime.isDayName("2026-10-01"))
        for name in ["2026-1-01", "2026-02-30", "1969-12-31", "2026_10_01", "2026-10-01x", "../2026-10"] {
            #expect(!HistoryTime.isDayName(name), "\(name)")
        }
        // The day the clocks go back in Chicago lasts 25 hours.
        let fallBack = try #require(HistoryTime.interval(ofDay: "2026-11-01", in: chicago))
        #expect(fallBack.duration == 25 * 3600)
        let plain = try #require(HistoryTime.interval(ofDay: "2026-10-01", in: chicago))
        #expect(plain.start.timeIntervalSince1970 == 1_790_830_800)
        #expect(plain.duration == 24 * 3600)
    }
}

@Suite struct HistoryNameTests {
    @Test func pageAndAudioNames() {
        #expect(LimitlessExportFolder.pageName(1) == "page-0001.json")
        #expect(LimitlessExportFolder.pageNumber("page-0001.json") == 1)
        #expect(LimitlessExportFolder.pageNumber("page-12345.json") == 12345)
        for name in ["page-1.json", "page-0000.json", "page-00001.json", "page-0001.json.part", "page-abcd.json"] {
            #expect(LimitlessExportFolder.pageNumber(name) == nil, "\(name)")
        }
        for name in ["0800-1000.ogg", "2200-2400.ogg", "0800-1000.recheck-1790000000.ogg"] {
            #expect(LimitlessExportFolder.isAudioName(name), "\(name)")
        }
        for name in ["0800-1000.ogg.part", "../0800-1000.ogg", "0800-1000.recheck-.ogg", "0800-1000.mp3", "x0800-1000.ogg",
                     "0800-1000.recheck-12a.ogg", "0800-1000.extra.ogg"] {
            #expect(!LimitlessExportFolder.isAudioName(name), "\(name)")
        }
    }

    @Test func jsonDepthIsCheckedBeforeParsing() {
        #expect(HistoryJSON.depth(of: Data(#"{"a":[{"b":"[[[[[[["}]}"#.utf8), atMost: 3))
        #expect(!HistoryJSON.depth(of: Data(String(repeating: "[", count: 100).utf8), atMost: 64))
        #expect(HistoryJSON.depth(of: Data(#"{"a":"\"[[[[["}"#.utf8), atMost: 1))
    }
}

@Suite struct HistoryIdentifierTests {
    /// Every imported ID is in the namespace, stable, and never a Keeper recording ID.
    @Test func entryIDsAreStableNamespacedAndNeverRecordings() {
        let one = HistoryIdentifiers.entryID(lifelogID: "ll-a")
        #expect(one == HistoryIdentifiers.entryID(lifelogID: "ll-a"))
        #expect(one != HistoryIdentifiers.entryID(lifelogID: "ll-b"))
        #expect(ImportedHistorySource.isWellFormed(one))
        #expect(ImportedHistorySource.claimsNamespace(one))
        #expect(!PrivateMarkSet.isRecordingID(one))
        // A lifelog ID shaped like a Keeper recording ID still gets an imported ID.
        let shaped = HistoryIdentifiers.entryID(lifelogID: "dev:1:e1:10:0")
        #expect(ImportedHistorySource.isWellFormed(shaped))
        #expect(!PrivateMarkSet.isRecordingID(shaped))
    }

    @Test func entriesOfferOnlyTheirImportedSource() {
        let entry = HistoryEntry(id: HistoryIdentifiers.entryID(lifelogID: "x"), title: "t", start: Date(timeIntervalSince1970: 0),
                                 end: Date(timeIntervalSince1970: 1), sourceDay: "2026-10-01", timeZone: nil, complete: true,
                                 updated: nil, segments: [])
        #expect(entry.sourced(1).sources == [entry.id])
        #expect(HistoryEntrySummary(id: entry.id, title: "t", start: entry.start, end: entry.end, complete: true,
                                    sourceDay: "2026-10-01").sourceLabel == "Limitless history")
    }
}
