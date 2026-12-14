import Foundation
import XCTest
@testable import PendantKeeper

final class SpeakerLabelTests: XCTestCase {
    func testSavedPeopleSurviveReopeningWithoutLabellingAnotherPassage() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = SpeakerFile(file: dir.appendingPathComponent("labels.json"))
        var book = try file.read()
        let me = try book.save("  First   Person ", isMe: true)
        let other = try book.save("Second", isMe: false)
        try book.label("a", as: me)
        try book.label("b", as: other)
        try file.write(book)
        var reopened = try file.read()
        XCTAssertEqual(reopened.me?.title, "First Person (me)")
        XCTAssertEqual(reopened.person(at: "a")?.id, me)
        XCTAssertEqual(reopened.person(at: "b")?.id, other)
        XCTAssertNil(reopened.person(at: "changed"))
        try reopened.label("b", as: me)
        _ = try reopened.save("Owner", isMe: true, editing: me)
        XCTAssertEqual(reopened.person(at: "a")?.title, "Owner (me)")
        XCTAssertEqual(reopened.person(at: "b")?.title, "Owner (me)")
        try reopened.label("a", as: nil)
        XCTAssertNil(reopened.person(at: "a"))
        XCTAssertEqual(reopened.person(at: "b")?.id, me)
        reopened.forget(me)
        try file.write(reopened)
        let saved = try file.read()
        XCTAssertNil(saved.me)
        XCTAssertNil(saved.person(at: "b"))
        XCTAssertEqual(saved.people.map(\.id), [other])
        XCTAssertThrowsError(try reopened.label("b", as: me))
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
        XCTAssertEqual(try Data(contentsOf: file), Data([0xff]))
    }
}
