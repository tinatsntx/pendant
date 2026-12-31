import Foundation
import PendantCore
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

    private func damageTimes(in file: SpeakerFile, to time: Any, where chosen: (Int) -> Bool) throws {
        try rewrite(file) { json in
            var spans = json["spans"] as? [[String: Any]] ?? []
            for index in spans.indices where chosen(index) { spans[index]["time"] = time }
            json["spans"] = spans
        }
    }

    /// The book as a build from before labels had a time would have left it.
    private func withoutTimes(_ book: SpeakerBook) throws -> SpeakerBook {
        let file = SpeakerFile(file: try folder().appendingPathComponent("speakers.json"))
        try file.write(book)
        try rewrite(file) { $0["spans"] = nil; $0["placed"] = nil }
        return try file.read()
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
        let saved = String(decoding: try JSONEncoder().encode(book), as: UTF8.self)
        XCTAssertFalse(saved.contains(ann.uuidString))
        XCTAssertFalse(saved.contains(said(0, 2, "a").id), "it replaced nobody")
        XCTAssertTrue(saved.contains(said(1, 4, "c").id), "it replaced Bo")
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
        let reversed: [String: Any] = ["recording": "r", "start": 9, "end": 1, "reading": 2]
        for time in ["?", reversed] as [Any] {
            try whole.write(to: file.file)
            try damageTimes(in: file, to: time) { $0 == 0 }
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

    func testExactWordsThatComeBackNeedMoreThanHalfToo() throws {
        for newer in ["named", "cleared", "forgotten"] {
            var (book, ann, bo) = try pair()
            try book.label(said(0, 4, "first"), as: ann)
            try book.label(said(0, 1.5, "a"), as: newer == "cleared" ? nil : bo)
            XCTAssertEqual(book.person(at: said(0, 4, "first"))?.id, ann, "most is still Ann's")
            try book.label(said(0, 2, "b"), as: newer == "cleared" ? nil : bo)
            if newer == "forgotten" { book.forget(bo) }
            XCTAssertNil(book.person(at: said(0, 4, "first")), newer)
            XCTAssertNil(book.person(at: said(0, 4, "other")), newer)
        }
    }

    func testAnExactHalfIsNotMoreThanHalfAfterRounding() throws {
        var (book, ann, bo) = try pair()
        try book.label(said(0, 2.448, "first"), as: ann)
        try book.label(said(0.595, 0.642, "a"), as: bo)
        try book.label(said(0.936, 2.113, "b"), as: bo)
        XCTAssertGreaterThan((0.642 - 0.595) + (2.113 - 0.936), 2.448 / 2, "1.224 s each, but not in floating point")
        XCTAssertNil(book.person(at: said(0, 2.448, "first")))
        XCTAssertNil(book.person(at: said(0, 2.448, "new")))
        // Late in a day-long recording, and a passage as short as they come.
        try book.label(said(86_400.1, 86_400.12, "c", in: "s"), as: ann)
        XCTAssertNil(book.person(at: said(86_400.1, 86_400.14, "new", in: "s")))
        XCTAssertEqual(book.person(at: said(86_400.1, 86_400.139, "new", in: "s"))?.id, ann)
        try book.label(said(0, 0.000_001, "d", in: "t"), as: ann)
        for words in ["d", "new"] { XCTAssertEqual(book.person(at: said(0, 0.000_001, words, in: "t"))?.id, ann) }
    }

    /// One sample of the 16 kHz audio is enough for a majority, however long the passage is.
    func testOneSampleMoreThanHalfIsAMajority() throws {
        for offset in [0, 172_800] as [Double] {
            for samples in [161, 1_000_001, 9_600_001] {
                func at(_ sample: Int) -> Double { offset + Double(sample) / 16_000 }
                var (book, ann, bo) = try pair()
                try book.label(said(at(0), at(samples), "first"), as: ann)
                try book.label(said(at(0), at(samples / 2), "a"), as: bo)
                for words in ["first", "new"] {
                    XCTAssertEqual(book.person(at: said(at(0), at(samples), words))?.id, ann, "\(samples) samples at \(offset)")
                }
                try book.label(said(at(0), at(samples / 2 + 1), "b"), as: bo)
                for words in ["first", "new"] {
                    XCTAssertEqual(book.person(at: said(at(0), at(samples), words))?.id, bo, "\(samples) samples at \(offset)")
                }
                // An even number of samples can be an exact half.
                XCTAssertNil(book.person(at: said(at(0), at(2 * (samples / 2 + 1)), "tie", in: "r")).flatMap { $0.id == bo ? $0 : nil })
            }
        }
    }

    /// The passage's own label is newer than what it replaced, even if its time can't be read any more.
    func testADamagedTimeNeverBringsAnOlderNameToItsExactPassage() throws {
        let file = SpeakerFile(file: try folder().appendingPathComponent("speakers.json"))
        for removed in [true, false] {
            for end in [2, 0.1] {
                var (book, ann, bo) = try pair()
                try book.label(said(0, 4, "first"), as: ann)
                try book.label(said(0, 4, "second"), as: removed ? nil : bo)
                let other = try book.save("Third", isMe: false)
                if end < 2 { try book.label(said(end, 2, "c"), as: other) }
                try book.label(said(0, end, "d"), as: ann)
                try file.write(book)
                try damageTimes(in: file, to: "?") { $0 == 1 }
                XCTAssertNil(try file.read().person(at: said(0, 4, "second")), "removed \(removed), \(end) s")
            }
        }
    }

    func testNewerLabelsOfTheSamePersonDoNotCountAgainstAnOlderOne() throws {
        var (book, ann, bo) = try pair()
        try book.label(said(0, 4, "old"), as: ann)
        book = try withoutTimes(book)
        try book.label(said(0, 1.5, "a"), as: ann)
        try book.label(said(1.5, 3, "b"), as: bo)
        XCTAssertEqual(book.person(at: said(0, 4, "old"))?.id, ann)
        try book.label(said(1, 1.5, "c"), as: bo)
        XCTAssertNil(book.person(at: said(0, 4, "old")), "half is Bo's now")
    }

    /// Every name must be the one that holds more than half of the passage on a plain timeline, painted in the
    /// order things happened, whether or not the words were labelled themselves.
    func testNamesMatchAPlainTimeline() throws {
        var seed: UInt64 = 42
        func random(_ below: Int) -> Int {
            seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Int((seed >> 33) % UInt64(below))
        }
        let length = 10
        for round in 0..<150 {
            var book = SpeakerBook()
            var people = try ["Ann", "Bo", "Cy"].map { try book.save($0, isMe: false) }
            var timeline = [UUID?](repeating: nil, count: length)
            var labelled: [(from: Int, to: Int, words: String)] = []
            // A fraction, so that sums round.
            func passage(_ from: Int, _ to: Int, _ words: String) -> SpeakerPassage { said(Double(from) * 0.102, Double(to) * 0.102, words) }
            func majority(_ from: Int, _ to: Int) -> UUID? {
                Set(timeline[from..<to]).first { id in id != nil && timeline[from..<to].filter { $0 == id }.count * 2 > to - from } ?? nil
            }
            func label(_ from: Int, _ to: Int, _ words: String, _ id: UUID?) throws {
                try book.label(passage(from, to, words), as: id)
                for cell in from..<to { timeline[cell] = id }
                labelled.append((from, to, words))
            }
            func change(_ count: Int) throws {
                for step in 0..<count {
                    if random(8) == 0, people.count > 1 {
                        let gone = people.remove(at: random(people.count))
                        book.forget(gone)
                        timeline = timeline.map { $0 == gone ? nil : $0 }
                    } else {
                        let who = random(4) == 0 ? nil : people[random(people.count)]
                        if random(4) == 0, let again = labelled.randomElement(at: random) {
                            try label(again.from, again.to, again.words, who)
                        } else {
                            let from = random(length - 1)
                            try label(from, from + 1 + random(length - from), "\(round) \(count) \(step)", who)
                        }
                    }
                }
            }
            func check(_ when: String) {
                for one in labelled {
                    XCTAssertEqual(book.person(at: passage(one.from, one.to, one.words))?.id, majority(one.from, one.to),
                                   "round \(round) \(when): exact \(one)")
                }
            }
            // One transcript labelled by an older build, so its passages don't overlap.
            var at = 0
            var older: [String: SpeakerTime] = [:]
            while at < length {
                let end = min(length, at + 1 + random(5))
                try label(at, end, "old", people[random(3)])
                older[passage(at, end, "old").id] = passage(at, end, "old").time
                at = end
            }
            book = try JSONDecoder().decode(SpeakerBook.self, from: JSONEncoder().encode(try withoutTimes(book)))
            try change(random(6))
            check("before the lookup")
            let waiting = book.unplaced
            book.place(SpeakerTimes(times: older.filter { waiting.contains($0.key) }))
            XCTAssertTrue(book.unplaced.isEmpty)
            for part in 0..<2 {
                check("after the lookup")
                for from in 0..<length {
                    for to in (from + 1)...length {
                        XCTAssertEqual(book.person(at: passage(from, to, "new"))?.id, majority(from, to), "round \(round): \(from)-\(to)")
                    }
                }
                if part == 0 { try change(1 + random(5)) }
            }
        }
    }

    func testARemovalWithADamagedTimeStaysRemoved() throws {
        let file = SpeakerFile(file: try folder().appendingPathComponent("speakers.json"))
        var (book, ann, bo) = try pair()
        try book.label(said(0, 4, "first"), as: ann)
        try book.label(said(0, 4, "second"), as: nil)
        try book.label(said(0, 4, "forgotten"), as: bo)
        book.place(SpeakerTimes())
        try file.write(book)
        try damageTimes(in: file, to: "?") { $0 > 0 }
        var saved = try file.read()
        for words in ["second", "forgotten"] {
            XCTAssertEqual(saved.person(at: said(0, 4, words))?.id, words == "second" ? nil : bo)
        }
        XCTAssertEqual(saved.unplaced, [said(0, 4, "second").id, said(0, 4, "forgotten").id])
        // Looked up in vain, saved without a time, and not looked up again at every start.
        saved.place(SpeakerTimes())
        saved.forget(bo)
        try file.write(saved)
        saved = try file.read()
        XCTAssertTrue(saved.unplaced.isEmpty)
        XCTAssertNil(saved.person(at: said(0, 4, "second")))
        XCTAssertNil(saved.person(at: said(0, 4, "forgotten")))
        XCTAssertEqual(saved.person(at: said(0, 4, "new"))?.id, ann, "the accepted limit")

        // Found again, a removal goes back to its own place: newer than the label it removed.
        (book, ann, bo) = try pair()
        try book.label(said(0, 4, "first"), as: ann)
        try book.label(said(0, 4, "second"), as: nil)
        try file.write(book)
        try damageTimes(in: file, to: "?") { $0 == 1 }
        saved = try file.read()
        XCTAssertEqual(saved.person(at: said(0, 4, "new"))?.id, ann)
        saved.place(SpeakerTimes(times: [said(0, 4, "second").id: try XCTUnwrap(said(0, 4).time)]))
        XCTAssertNil(saved.person(at: said(0, 4, "new")))
    }

    func testForgettingWhileOlderLabelsWaitKeepsTheirNamesReplaced() throws {
        var (book, ann, bo) = try pair()
        try book.label(said(0, 4, "old"), as: ann)
        book = try withoutTimes(book)
        try book.label(said(0, 4, "newer"), as: bo)
        book.forget(bo)
        book.place(SpeakerTimes(times: [said(0, 4, "old").id: try XCTUnwrap(said(0, 4).time)]))
        XCTAssertNil(book.person(at: said(0, 4, "newer")))
        XCTAssertNil(book.person(at: said(0, 4, "newest")))
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(book), as: UTF8.self).contains(bo.uuidString))
    }

    /// The older label's transcript was gone before its time could be found, or its time was damaged.
    func testForgettingKeepsANameReplacedWhoseTimeIsNeverFound() throws {
        let file = SpeakerFile(file: try folder().appendingPathComponent("speakers.json"))
        for damaged in [false, true] {
            var (book, ann, bo) = try pair()
            try book.label(said(0, 4, "old"), as: ann)
            if damaged {
                try file.write(book)
                try damageTimes(in: file, to: "?") { _ in true }
                book = try file.read()
            } else {
                book = try withoutTimes(book)
            }
            book.place(SpeakerTimes())
            XCTAssertTrue(book.unplaced.isEmpty)
            try book.label(said(0, 2, "newer"), as: bo)
            XCTAssertNil(book.person(at: said(0, 4, "old")))
            book.forget(bo)
            XCTAssertNil(book.person(at: said(0, 4, "old")), "damaged \(damaged)")
        }
    }

    func testACancelledLookupStopsAtTheNextTranscript() async throws {
        let dir = try folder()
        let file = SpeakerFile(file: dir.appendingPathComponent("speakers.json"))
        let transcripts = dir.appendingPathComponent("recordings", isDirectory: true)
        try FileManager.default.createDirectory(at: transcripts, withIntermediateDirectories: true)
        var (book, ann, _) = try pair()
        try book.label(said(0, 2, "one"), as: ann)
        try file.write(withoutTimes(book))
        try saveTranscript([(0, 2, "one")], of: "r", in: transcripts)
        let cancelled = await Task { () -> Result<SpeakerTimes?, any Error> in
            withUnsafeCurrentTask { $0?.cancel() }
            return Result { try file.findTimes(in: transcripts) }
        }.value
        XCTAssertNil(try cancelled.get())
        XCTAssertEqual(try file.findTimes(in: transcripts)?.times.count, 1)
    }

    @MainActor
    func testACancelledCallerStopsItsLookupAndGoesNoFurther() async throws {
        let lookups = SpeakerLookups()
        let (started, start) = AsyncStream<Void>.makeStream()
        // It finished reading, but its caller had already given up.
        let part = SpeakerTimes(times: ["a": try XCTUnwrap(said(0, 1).time)])
        var saved: [SpeakerTimes] = []
        let caller = Task { @MainActor in
            try await lookups.run(find: {
                start.yield()
                while !Task.isCancelled { usleep(1_000) }
                return part
            }, save: { saved.append($0) })
        }
        for await _ in started { break }
        caller.cancel()
        let result = await caller.result
        XCTAssertThrowsError(try result.get()) { XCTAssertTrue($0 is CancellationError) }
        XCTAssertEqual(saved, [SpeakerTimes(times: part.times, complete: false)], "what it found is kept, and it looks again")
        // Cancelled before it began: it doesn't look at all.
        let late = Task { @MainActor in
            withUnsafeCurrentTask { $0?.cancel() }
            try await lookups.run(find: { part }, save: { saved.append($0) })
        }
        let lateResult = await late.result
        XCTAssertThrowsError(try lateResult.get())
        XCTAssertEqual(saved.count, 1)
    }

    @MainActor
    func testALockStopsEveryLookupAndNothingIsWritten() async throws {
        let lookups = SpeakerLookups()
        let (started, start) = AsyncStream<Void>.makeStream()
        var saved = 0
        let callers = (0..<2).map { _ in
            Task { @MainActor in
                try await lookups.run(find: {
                    start.yield()
                    while !Task.isCancelled { usleep(1_000) }
                    return SpeakerTimes()
                }, save: { _ in saved += 1 })
            }
        }
        var count = 0
        for await _ in started { count += 1; if count == 2 { break } }
        lookups.stop()
        for caller in callers { try await caller.value }
        XCTAssertEqual(saved, 0)
        try await lookups.run(find: { SpeakerTimes() }, save: { _ in saved += 1 })
        XCTAssertEqual(saved, 1, "after the unlock")
    }

    @MainActor
    func testAFailedLookupIsTriedAgainByTheNextCaller() async throws {
        let lookups = SpeakerLookups()
        var saves = 0
        try await lookups.run(find: { throw CocoaError(.fileReadNoPermission) }, save: { _ in saves += 1 })
        XCTAssertEqual(saves, 0)
        try await lookups.run(find: { SpeakerTimes() }, save: { _ in saves += 1; throw CocoaError(.fileWriteOutOfSpace) })
        try await lookups.run(find: { SpeakerTimes() }, save: { _ in saves += 1 })
        XCTAssertEqual(saves, 2)
    }

    /// Nothing in a saved transcript says how its pages were read. Version 2 dates from before speaker names, so
    /// every name was given on it or on a transcript Keeper already queued again for its changed length.
    func testAChangeInHowPagesAreReadNeedsADecisionAboutNames() {
        XCTAssertEqual(FlashPage.interpretationRevision, 2, """
            Speaker names compare times by this number. Before raising it, decide how to treat a name given, or \
            looked up, on a transcript from the old reading: it would be saved with the new number although its \
            times may not fit the audio. See "Speaker names" in ios/PendantKeeper/README.md.
            """)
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
        let wait = "try await KeeperSpeakers.shared.placeOlderLabels()\n"
        XCTAssertTrue(try source("PendantKeeper/App/RecordingsTab.swift").contains(wait + "            try await index.prepareDownload(recording)"))
        let auto = try source("PendantKeeper/App/KeeperAutoTranscription.swift")
        let refresh = try XCTUnwrap(auto.range(of: "private func refresh() async throws -> RecordingIndex.Snapshot {"))
        let scan = try XCTUnwrap(auto.range(of: "media.automaticScans.read(generation"))
        let process = try XCTUnwrap(auto.range(of: "private func process(deadline:"))
        let reuse = try XCTUnwrap(auto.range(of: "snapshot = try await input.read"))
        XCTAssertTrue(auto[refresh.upperBound..<scan.lowerBound].contains(wait))
        XCTAssertTrue(auto[process.upperBound..<reuse.lowerBound].contains(wait))
        XCTAssertTrue(try source("PendantKeeper/App/SpeakerLabels.swift").contains("func lock() { book = nil; lookups.stop() }"))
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

private extension Array {
    func randomElement(at random: (Int) -> Int) -> Element? { isEmpty ? nil : self[random(count)] }
}
