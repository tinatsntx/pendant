import Foundation
import XCTest
@testable import PendantKeeper

final class SpeakerLabelTests: XCTestCase {
    /// A passage on its own recording, so nothing but its own label can name it.
    private func passage(_ name: String) -> SpeakerPassage {
        SpeakerPassage(recordingID: name, start: 0, end: 2, text: name)
    }

    /// `words` between two times of one recording.
    private func said(_ start: Double, _ end: Double, _ words: String = "new words", in recording: String = "r",
                      reading: Int = 2) -> SpeakerPassage {
        SpeakerPassage(recordingID: recording, start: start, end: end, text: words, reading: reading)
    }

    private func pair() throws -> (book: SpeakerBook, ann: UUID, bo: UUID) {
        var book = SpeakerBook()
        let ann = try book.save("Ann", isMe: false)
        let bo = try book.save("Bo", isMe: false)
        return (book, ann, bo)
    }

    private func folder() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    /// Changes the saved JSON as another build, or damage, would.
    private func rewrite(_ file: SpeakerFile, _ change: (inout [String: Any]) -> Void) throws {
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file.file)) as? [String: Any])
        change(&json)
        try JSONSerialization.data(withJSONObject: json).write(to: file.file)
    }

    private func saveTranscript(_ passages: [(Double, Double, String)], of recording: String, in folder: URL) throws {
        let segments = passages.map { ["startOffset": $0.0, "endOffset": $0.1, "text": $0.2] as [String: Any] }
        try JSONSerialization.data(withJSONObject: ["recordingID": recording, "segments": segments])
            .write(to: folder.appendingPathComponent(recording + ".json"))
    }

    /// The key every saved label was made with. If it changed, all of them would be lost.
    func testKeysMatchLabelsAlreadySaved() {
        XCTAssertEqual(said(1.5, 3.25, " two   words ", in: "d:1:e:2:0").id, "e446eca39b5bda4935cde981d2bb0a948cbc1fcf414f799e15a330c251bba836")
    }

    func testNameSurvivesNewWordsAndTimes() throws {
        var (book, ann, bo) = try pair()
        try book.label(said(10, 12, "hello there"), as: ann)
        try book.label(said(12, 14, "good morning"), as: bo)
        // Nothing runs when the transcript is replaced, so this is also the locked iPhone.
        XCTAssertEqual(book.person(at: said(10, 12, "hola"))?.id, ann)
        XCTAssertEqual(book.person(at: said(10.4, 12.3))?.id, ann)
        XCTAssertEqual(book.person(at: said(10, 11))?.id, ann, "split")
        XCTAssertEqual(book.person(at: said(11, 12))?.id, ann, "split")
        XCTAssertNil(book.person(at: said(11, 13)), "half each")
        XCTAssertEqual(book.person(at: said(10.5, 13))?.id, ann, "most of it")
        XCTAssertEqual(book.person(at: said(11.5, 14))?.id, bo, "most of it")
        XCTAssertNil(book.person(at: said(8, 12)), "exactly half")
        XCTAssertNil(book.person(at: said(6, 12)), "mostly someone else")
        XCTAssertNil(book.person(at: said(14, 16)))
        XCTAssertNil(book.person(at: said(10, 12, in: "another")), "same times in another recording")
        // The label is kept for a later transcript that fits.
        XCTAssertEqual(book.person(at: said(10, 12, "again"))?.id, ann)
        XCTAssertEqual(book.person(at: said(10, 12, "hello there"))?.id, ann)
    }

    func testMergedPassagesOfOnePersonAddUpOnce() throws {
        var (book, ann, _) = try pair()
        try book.label(said(0, 2, "a"), as: ann)
        try book.label(said(2, 4, "b"), as: ann)
        XCTAssertEqual(book.person(at: said(0, 5))?.id, ann)
        try book.label(said(0, 2, "c"), as: ann)
        try book.label(said(0, 2, "d"), as: ann)
        XCTAssertNil(book.person(at: said(0, 8)), "four seconds named several times are still four")
    }

    func testChangedNameWinsAfterEveryLaterTranscript() throws {
        var (book, ann, bo) = try pair()
        try book.label(said(0, 4, "first"), as: ann)
        try book.label(said(0.5, 4, "second"), as: bo)
        XCTAssertEqual(book.person(at: said(0.5, 4, "second"))?.id, bo)
        XCTAssertEqual(book.person(at: said(0, 4, "third"))?.id, bo)
        XCTAssertEqual(book.person(at: said(0, 4, "first"))?.id, bo, "the first words came back")
        XCTAssertEqual(book.person(at: said(0, 0.5))?.id, ann, "the rest keeps its name")
        // Forgetting the newer person must not bring the replaced name back.
        book.forget(bo)
        XCTAssertNil(book.person(at: said(0.5, 4, "third")))
    }

    func testClearedNameStaysCleared() throws {
        var (book, ann, _) = try pair()
        try book.label(said(0, 4, "first"), as: ann)
        try book.label(said(0.5, 4, "second"), as: nil)
        for words in ["first", "second", "third"] {
            XCTAssertNil(book.person(at: said(0.5, 4, words)))
            XCTAssertNil(book.person(at: said(0, 4, words)))
        }
        try book.label(said(0, 4, "third"), as: ann)
        XCTAssertEqual(book.person(at: said(0, 4, "fourth"))?.id, ann, "named again")
    }

    func testForgottenPersonLeavesNoTimes() throws {
        var (book, ann, bo) = try pair()
        try book.label(said(0, 2, "a"), as: ann)
        try book.label(said(2, 4, "b"), as: bo)
        try book.label(said(1, 4, "c"), as: ann)
        book.forget(ann)
        XCTAssertNil(book.person(at: said(0, 2)))
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(book), as: UTF8.self).contains(ann.uuidString))
    }

    func testTimesThatCoverNothingKeepOnlyTheExactLabel() throws {
        let file = SpeakerFile(file: try folder().appendingPathComponent("speakers.json"))
        var (book, ann, _) = try pair()
        let odd: [(Double, Double)] = [(3, 3), (5, 4), (.nan, 2), (0, .infinity), (-.infinity, .infinity)]
        for (start, end) in odd { try book.label(said(start, end, "x"), as: ann) }
        try file.write(book)
        let saved = try file.read()
        for (start, end) in odd {
            XCTAssertEqual(saved.person(at: said(start, end, "x"))?.id, ann)
            XCTAssertNil(saved.person(at: said(start, end, "y")))
        }
        XCTAssertNil(saved.person(at: said(2, 6)))
    }

    /// Reading the pages differently can move the sound an offset names.
    func testTimesFromAnotherReadingOfThePagesAreNotMatched() throws {
        var (book, ann, bo) = try pair()
        try book.label(said(0, 4, "same"), as: ann)
        XCTAssertNil(book.person(at: said(0, 4, "other", reading: 3)))
        XCTAssertEqual(book.person(at: said(0, 4, "same", reading: 3))?.id, ann)
        try book.label(said(0, 4, "other", reading: 3), as: bo)
        XCTAssertEqual(book.person(at: said(0, 4, "new", reading: 3))?.id, bo)
        XCTAssertNil(book.person(at: said(0, 4, "new")))
    }

    func testAnOlderBuildKeepsItsLabelsAndTheTimesComeBack() throws {
        /// The format before labels had a time.
        struct Older: Codable {
            struct Person: Codable { let id: UUID; var name: String; var isMe: Bool }
            var people: [Person]
            var labels: [String: UUID]
        }
        let dir = try folder()
        let file = SpeakerFile(file: dir.appendingPathComponent("speakers.json"))
        let transcripts = dir.appendingPathComponent("recordings", isDirectory: true)
        try FileManager.default.createDirectory(at: transcripts, withIntermediateDirectories: true)
        var (book, ann, bo) = try pair()
        try book.label(said(0, 2, "still saved"), as: ann)
        try book.label(said(0, 2, "replaced", in: "s"), as: bo)
        try file.write(book)

        var older = try JSONDecoder().decode(Older.self, from: Data(contentsOf: file.file))
        XCTAssertEqual(older.labels[said(0, 2, "still saved").id], ann)
        older.labels[said(2, 4, "named there").id] = bo
        try JSONEncoder().encode(older).write(to: file.file)

        try saveTranscript([(0, 2, "still  saved"), (2, 4, "named there"), (4, 6, "nobody")], of: "r", in: transcripts)
        try saveTranscript([(0, 2, "other words")], of: "s", in: transcripts)
        try Data("not json".utf8).write(to: transcripts.appendingPathComponent("damaged.json"))
        var back = try file.read()
        XCTAssertEqual(back.unplaced.count, 3)
        XCTAssertNil(back.person(at: said(0, 2)))
        let found = try XCTUnwrap(file.findTimes(in: transcripts))
        XCTAssertEqual(found.times.count, 2)
        XCTAssertTrue(found.complete, "a damaged transcript has no passages to wait for")
        back.place(found)
        let once = back
        back.place(found)
        XCTAssertEqual(back, once)
        try file.write(back)
        back = try file.read()
        XCTAssertEqual(back.person(at: said(0, 2))?.id, ann)
        XCTAssertEqual(back.person(at: said(2, 4))?.id, bo)
        XCTAssertNil(back.person(at: said(4, 6)))
        XCTAssertEqual(back.person(at: said(0, 2, "replaced", in: "s"))?.id, bo, "its transcript is gone, the label is not")
        XCTAssertNil(try file.findTimes(in: transcripts), "once")
    }

    func testAnInterruptedLookupLosesNothingAndRunsAgain() throws {
        let dir = try folder()
        let file = SpeakerFile(file: dir.appendingPathComponent("speakers.json"))
        let transcripts = dir.appendingPathComponent("recordings", isDirectory: true)
        var (book, ann, bo) = try pair()
        try book.label(said(0, 2, "one"), as: ann)
        try book.label(said(0, 2, "two", in: "s"), as: ann)
        try file.write(book)
        try rewrite(file) { $0["spans"] = nil; $0["placed"] = nil }
        let before = try Data(contentsOf: file.file)
        XCTAssertThrowsError(try file.findTimes(in: transcripts), "no transcripts folder")
        // A transcript that can't be read now: a folder in its place.
        try FileManager.default.createDirectory(at: transcripts.appendingPathComponent("s.json"), withIntermediateDirectories: true)
        XCTAssertNil(try file.findTimes(in: transcripts), "nothing found and not finished")
        try saveTranscript([(0, 2, "one")], of: "r", in: transcripts)
        let partial = try XCTUnwrap(file.findTimes(in: transcripts))
        XCTAssertFalse(partial.complete)
        XCTAssertEqual(try Data(contentsOf: file.file), before, "looking writes nothing")

        // Meanwhile the owner names someone else on newer words, and removes a label.
        book = try file.read()
        try book.label(said(0, 2, "newer"), as: bo)
        book.place(partial)
        XCTAssertEqual(book.person(at: said(0, 2, "newest"))?.id, bo)
        XCTAssertEqual(book.unplaced, [said(0, 2, "two", in: "s").id])
        try file.write(book)
        try FileManager.default.removeItem(at: transcripts.appendingPathComponent("s.json"))
        try saveTranscript([(0, 2, "two")], of: "s", in: transcripts)
        let rest = try XCTUnwrap(file.findTimes(in: transcripts))
        XCTAssertTrue(rest.complete)
        var cleared = try file.read()
        try cleared.label(said(0, 2, "two", in: "s"), as: nil)
        cleared.place(rest)
        XCTAssertNil(cleared.person(at: said(0, 2, in: "s")))
        book.place(rest)
        XCTAssertEqual(book.person(at: said(0, 2, in: "s"))?.id, ann)
        XCTAssertTrue(book.unplaced.isEmpty)
    }

    func testADamagedTimeCostsOnlyItself() throws {
        let file = SpeakerFile(file: try folder().appendingPathComponent("speakers.json"))
        var (book, ann, bo) = try pair()
        try book.label(said(0, 2, "a"), as: ann)
        try book.label(said(2, 4, "b"), as: bo)
        book.place(SpeakerTimes())
        try file.write(book)
        let whole = try Data(contentsOf: file.file)
        let damage: [(inout [String: Any]) -> Void] = [
            { span in span["time"] = "?" },
            { span in span["person"] = "?" },
            { span in span["time"] = ["recording": "r", "start": 9, "end": 1, "reading": 2] },
        ]
        for change in damage {
            try whole.write(to: file.file)
            try rewrite(file) { json in
                var spans = json["spans"] as? [[String: Any]] ?? []
                change(&spans[0])
                json["spans"] = spans
            }
            let saved = try file.read()
            XCTAssertEqual(saved.people, book.people)
            XCTAssertEqual(saved.person(at: said(0, 2, "a"))?.id, ann)
            XCTAssertNil(saved.person(at: said(0, 2)))
            XCTAssertEqual(saved.person(at: said(2, 4))?.id, bo)
            XCTAssertEqual(saved.unplaced, [said(0, 2, "a").id], "looked up again")
        }
        try whole.write(to: file.file)
        try rewrite(file) { $0["spans"] = "?" }
        XCTAssertEqual(try file.read().person(at: said(2, 4, "b"))?.id, bo)
        XCTAssertEqual(try file.read().unplaced.count, 2)
    }

    /// The SwiftUI side can't run here: both screens and every replacement of a transcript.
    func testScreensShareTheLookupAndReplacementsWaitForOlderLabels() throws {
        let ios = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        func source(_ path: String) throws -> String {
            try String(contentsOf: ios.appendingPathComponent(path), encoding: .utf8).replacingOccurrences(of: "\r\n", with: "\n")
        }
        for screen in ["RecordingsTab", "RecentConversations"] {
            XCTAssertTrue(try source("PendantKeeper/App/\(screen).swift").contains("SpeakerButton(passage: SpeakerPassage(recordingID:"))
        }
        let wait = "await KeeperSpeakers.shared.placeOlderLabels()\n"
        XCTAssertTrue(try source("PendantKeeper/App/RecordingsTab.swift").contains(wait + "            try await index.prepareDownload(recording)"))
        let auto = try source("PendantKeeper/App/KeeperAutoTranscription.swift")
        let refresh = try XCTUnwrap(auto.range(of: "private func refresh() async throws -> RecordingIndex.Snapshot {"))
        XCTAssertLessThan(try XCTUnwrap(auto.range(of: wait)).lowerBound, try XCTUnwrap(auto.range(of: "scans.read(generation")).lowerBound)
        XCTAssertGreaterThan(try XCTUnwrap(auto.range(of: wait)).lowerBound, refresh.lowerBound)
        // Where `findTimes` looks for the saved transcripts.
        XCTAssertTrue(try source("PendantTranscripts/Sources/PendantTranscripts/TranscriptStore.swift")
            .contains("records = directory.appending(path: \"recordings\", directoryHint: .isDirectory)"))
    }

    func testSavedPeopleSurviveReopeningWithoutLabellingAnotherPassage() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = SpeakerFile(file: dir.appendingPathComponent("labels.json"))
        var book = try file.read()
        let me = try book.save("  First   Person ", isMe: true)
        let other = try book.save("Second", isMe: false)
        try book.label(passage("a"), as: me)
        try book.label(passage("b"), as: other)
        try file.write(book)
        var reopened = try file.read()
        XCTAssertEqual(reopened.me?.title, "First Person (me)")
        XCTAssertEqual(reopened.person(at: passage("a"))?.id, me)
        XCTAssertEqual(reopened.person(at: passage("b"))?.id, other)
        XCTAssertNil(reopened.person(at: passage("changed")))
        try reopened.label(passage("b"), as: me)
        _ = try reopened.save("Owner", isMe: true, editing: me)
        XCTAssertEqual(reopened.person(at: passage("a"))?.title, "Owner (me)")
        XCTAssertEqual(reopened.person(at: passage("b"))?.title, "Owner (me)")
        try reopened.label(passage("a"), as: nil)
        XCTAssertNil(reopened.person(at: passage("a")))
        XCTAssertEqual(reopened.person(at: passage("b"))?.id, me)
        reopened.forget(me)
        try file.write(reopened)
        let saved = try file.read()
        XCTAssertNil(saved.me)
        XCTAssertNil(saved.person(at: passage("b")))
        XCTAssertEqual(saved.people.map(\.id), [other])
        XCTAssertThrowsError(try reopened.label(passage("b"), as: me))
    }

    func testNoAccidentalSecondMeOrDuplicateName() throws {
        var book = SpeakerBook()
        let me = try book.save("Person", isMe: true)
        let saved = book
        XCTAssertThrowsError(try book.save("New", isMe: true))
        XCTAssertThrowsError(try book.save(" pErSoN ", isMe: false))
        XCTAssertThrowsError(try book.save(" \t ", isMe: false))
        XCTAssertThrowsError(try book.save(String(repeating: "a", count: 61), isMe: false))
        XCTAssertEqual(book, saved)
        _ = try book.save("Person", isMe: false, editing: me)
        XCTAssertNil(book.me)
    }

    func testCorruptFileDoesNotLookLikeANewDirectory() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        try Data([0xff]).write(to: file)
        XCTAssertThrowsError(try SpeakerFile(file: file).read())
        XCTAssertThrowsError(try SpeakerFile(file: file).findTimes(in: file.deletingLastPathComponent()))
        XCTAssertEqual(try Data(contentsOf: file), Data([0xff]))
    }
}
