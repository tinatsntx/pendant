import Foundation
import Testing
@testable import PendantModels

// The lossless JSON reader behind settings edits. Synthetic data only.

private func source(_ text: String) throws -> JSONSource { try JSONSource(Data(text.utf8)) }
private func string(_ data: Data?) -> String? { data.map { String(decoding: $0, as: UTF8.self) } }

@Test(arguments: [
    "{\"a\":1,}", "[1,]", "{\"a\":01}", "{\"a\":1.}", "{\"a\":.5}", "{\"a\":+1}", "{\"a\":1e}", "{\"a\":NaN}",
    "{\"a\":\"\\ud83d\"}", "{\"a\":\"\\ude00\"}", "{\"a\":\"\\x41\"}", "{\"a\":\"tab\there\"}", "{\"a\":1} x",
    "{\"a\":1 // note\n}", "{'a':1}", "{\"a\" 1}", "{\"a\":tru}", "", "{\"a\":1,\"a\":1}",
])
func strictJSONIsRequired(text: String) {
    #expect(throws: JSONSource.ParseError.self) { try source(text) }
}

@Test func invalidUTF8AndDeepNestingAreRefused() {
    #expect(throws: JSONSource.ParseError.self) { try JSONSource(Data([0x7B, 0x22, 0x61, 0x22, 0x3A, 0x22, 0xFF, 0x22, 0x7D])) }
    let deep = String(repeating: "[", count: JSONSource.maximumDepth + 1) + String(repeating: "]", count: JSONSource.maximumDepth + 1)
    #expect(throws: JSONSource.ParseError.self) { try source(deep) }
    let limit = String(repeating: "[", count: JSONSource.maximumDepth) + String(repeating: "]", count: JSONSource.maximumDepth)
    #expect(throws: Never.self) { try source(limit) }
}

@Test func exactValuesKeepNumberTextAndScalars() throws {
    #expect(try source(#"{"n":1.0}"#).exact != source(#"{"n":1}"#).exact)
    #expect(try source(#"{"n":9007199254740993}"#).exact != source(#"{"n":9007199254740992}"#).exact)
    #expect(try source("{\"s\":\"\\u00e9\"}").exact == source("{\"s\":\"\u{e9}\"}").exact)
    #expect(try source("{\"s\":\"\\u00e9\"}").exact != source("{\"s\":\"e\\u0301\"}").exact)
    #expect(try source("{\"s\":\"\\ud83d\\ude00\"}").exact == source("{\"s\":\"\u{1F600}\"}").exact)
    #expect(try source(#"{"a":1,"b":2}"#).exact == source(#"{ "b": 2, "a": 1 }"#).exact)
}

@Test func settingReplacesOnlyTheValue() throws {
    let text = "\u{FEFF}{ \"x\": 1.50, \"routes\": { \"ask\": [\"a/b\"], \"z\": 7e1 } }"
    let edited = try source(text).setting(["routes", "ask"], to: #"["c/d"]"#)
    #expect(string(edited) == "\u{FEFF}{ \"x\": 1.50, \"routes\": { \"ask\": [\"c/d\"], \"z\": 7e1 } }")
}

@Test func settingAddsMissingMembersInTheFilesStyle() throws {
    let pretty = "{\n  \"schema\" : 1,\n  \"note\" : 2\n}"
    #expect(try string(source(pretty).setting(["routes", "ask"], to: "[]")) ==
            "{\n  \"schema\" : 1,\n  \"note\" : 2,\n  \"routes\": {\"ask\": []}\n}")
    #expect(try string(source(#"{"schema":1,"routes":{}}"#).setting(["routes", "ask"], to: "[]")) ==
            #"{"schema":1,"routes":{"ask": []}}"#)
    #expect(try string(source(#"{"a":{"b":1}}"#).setting(["a", "c", "d"], to: "true")) == #"{"a":{"b":1, "c": {"d": true}}}"#)
    #expect(throws: JSONSource.ParseError.self) { try source(#"{"routes":[]}"#).setting(["routes", "ask"], to: "[]") }
    // A comma with space before it is not copied into the new member.
    #expect(try string(source("{ \"a\": 1 ,\n  \"b\": 2 }").setting(["c"], to: "3")) == "{ \"a\": 1 ,\n  \"b\": 2,\n  \"c\": 3 }")
}

@Test func removingTakesTheCommaAndEmptiedParents() throws {
    #expect(try string(source(#"{"s":1,"r":{"a":[1],"b":[2]}}"#).removing(["r", "a"])) == #"{"s":1,"r":{"b":[2]}}"#)
    #expect(try string(source(#"{"s":1,"r":{"a":[1],"b":[2]}}"#).removing(["r", "b"])) == #"{"s":1,"r":{"a":[1]}}"#)
    #expect(try string(source(#"{"s":1, "r":{"a":[1]}}"#).removing(["r", "a"])) == #"{"s":1}"#)
    #expect(try string(source(#"{"r":{"a":[1]}, "s":1}"#).removing(["r", "a"])) == #"{"s":1}"#)
    #expect(try source(#"{"s":1}"#).removing(["r", "a"]) == nil)
}

@Test func quotedStringsRoundTrip() throws {
    let raw = "a\"b\\c/d\n\u{01}\u{e9}"
    let quoted = JSONSource.quoted(raw)
    #expect(quoted == "\"a\\\"b\\\\c/d\\n\\u0001\u{e9}\"")
    guard case .object(let members) = try source("{\"k\":\(quoted)}").root.value,
          case .string(let scalars) = members.first?.node.value else {
        Issue.record("Not parsed as a string")
        return
    }
    #expect(scalars == Array(raw.unicodeScalars))
}
