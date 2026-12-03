import Foundation
import Testing
@testable import PendantModels

// Repros for the third PR #14 review (bbec394) and the focused checks after it. Synthetic data only.

private func temporaryLibrary() throws -> AssistantLibrary {
    let support = FileManager.default.temporaryDirectory.appending(path: "assistant-r3-\(UUID().uuidString)", directoryHint: .isDirectory)
    let library = AssistantLibrary(support: support)
    try FileManager.default.createDirectory(at: library.directory, withIntermediateDirectories: true)
    return library
}

/// A JSON `\uXXXX` escape, built in code so no tool or editor can turn it into the character.
private func esc(_ scalar: UInt32) -> String { "\\" + "u" + String(format: "%04x", scalar) }

private let full = #""allowHomeNetwork":false,"allowOffDeviceInBackground":false"#
private let cloudOn = #""ask":{"allowHomeNetwork":false,"allowCloud":true,"allowOffDeviceInBackground":false}"#

private func encoded(_ text: String, _ encoding: String) -> Data {
    switch encoding {
    case "utf8": return Data(text.utf8)
    case "utf8-bom": return Data([0xEF, 0xBB, 0xBF]) + Data(text.utf8)
    case "utf16le": return text.data(using: .utf16LittleEndian)!
    case "utf16be": return text.data(using: .utf16BigEndian)!
    case "utf16le-bom": return Data([0xFF, 0xFE]) + text.data(using: .utf16LittleEndian)!
    case "utf16be-bom": return Data([0xFE, 0xFF]) + text.data(using: .utf16BigEndian)!
    case "utf32le": return text.data(using: .utf32LittleEndian)!
    case "utf32be": return text.data(using: .utf32BigEndian)!
    case "utf32le-bom": return Data([0xFF, 0xFE, 0x00, 0x00]) + text.data(using: .utf32LittleEndian)!
    default: return Data([0x00, 0x00, 0xFE, 0xFF]) + text.data(using: .utf32BigEndian)!
    }
}

private let encodings = ["utf8", "utf8-bom", "utf16le", "utf16be", "utf16le-bom", "utf16be-bom",
                         "utf32le", "utf32be", "utf32le-bom", "utf32be-bom"]

// A switch written twice must not load as whichever value the decoder keeps, in any encoding, literally
// or through an escape. Every other field is present, so only the repeated key can make the file unusable.
@Test(arguments: encodings)
func conflictingSwitchesFallBackOnDevice(encoding: String) throws {
    let escapedCloud = "allowCl" + esc(0x6F) + "ud"
    let templates = [
        #"{"schema":1,"features":{"ask":{FULL,"allowCloud":true,"allowCloud":false}}}"#,
        #"{"schema":1,"features":{"ask":{FULL,"allowCloud":false,"allowCloud":true}}}"#,
        #"{"schema":1,"features":{"ask":{FULL,"allowCloud":true}},"features":{}}"#,
        #"{"schema":1,"features":{"ask":{FULL,"allowCloud":true,"ESCAPED":false}}}"#,
    ]
    for template in templates {
        let library = try temporaryLibrary()
        defer { try? FileManager.default.removeItem(at: library.support) }
        let text = template.replacingOccurrences(of: "FULL", with: full).replacingOccurrences(of: "ESCAPED", with: escapedCloud)
        try encoded(text, encoding).write(to: library.featureSettingsURL)
        let settings = library.loadFeatureSettings()
        guard case .rejected(let issues) = settings.state else { Issue.record("\(encoding) loaded \(text)"); continue }
        #expect(issues.contains { $0.message.contains("appears more than once") }, "\(encoding): \(text)")
        #expect(settings.policies.isEmpty)
    }
}

// Files earlier builds used must still be used: any encoding, deep unknown fields, keys that differ by
// Unicode scalar even when they look alike, and numbers the decoder skips.
// Linux's decoder reads a UTF-32LE mark as UTF-16LE and cannot read such a file in any build, so that
// one encoding is left out here; the repeated-key check itself is tested with it above and below.
@Test(arguments: ["utf8", "utf8-bom", "utf16le", "utf16be", "utf16le-bom", "utf16be-bom", "utf32le", "utf32be", "utf32be-bom"])
func previouslyUsedSwitchesStillApply(encoding: String) throws {
    let deep = String(repeating: "[", count: 65) + String(repeating: "]", count: 65)
    let lookalike = "\"" + esc(0xE9) + "\":1,\"e" + esc(0x301) + "\":2,\"\u{E9}x\":3,\"\u{122}\":4,\"\":5"
    let texts = [
        "{\"schema\":1,\"features\":{\(cloudOn)}}",
        "{\"schema\":1,\"future\":\(deep),\"features\":{\(cloudOn)}}",
        "{\"schema\":1,\"future\":{\(lookalike)},\"features\":{\(cloudOn)}}",
    ]
    for text in texts {
        let library = try temporaryLibrary()
        defer { try? FileManager.default.removeItem(at: library.support) }
        try encoded(text, encoding).write(to: library.featureSettingsURL)
        let settings = library.loadFeatureSettings()
        #expect(settings.state == .applied, "\(encoding): \(text)")
        #expect(settings.policies[.ask]?.allowCloud == true)
    }
}

// The owner's config layer is not used when it repeats a key, including through an escape.
@Test(arguments: encodings)
func aUserConfigThatRepeatsAKeyIsNotUsed(encoding: String) throws {
    let texts = [
        #"{"schema":1,"routes":{"ask":["apple/system"],"ask":["apple/system"]}}"#,
        #"{"schema":1,"routes":{"ask":["apple/system"],""# + esc(0x61) + #"sk":["apple/system"]}}"#,
    ]
    for text in texts {
        let library = try temporaryLibrary()
        defer { try? FileManager.default.removeItem(at: library.support) }
        try encoded(text, encoding).write(to: library.userConfigURL)
        let catalog = try library.loadCatalog()
        guard case .rejected(let issues) = catalog.userLayer else { Issue.record("\(encoding) used \(text)"); continue }
        #expect(issues.contains { $0.message.contains("appears more than once") })
    }
}

@Test func aUserConfigWithLookalikeKeysOrSkippedNumbersStillApplies() throws {
    let texts = [
        #"{"schema":1,"future":{""# + esc(0xE9) + #"":1,"e"# + esc(0x301) + #"":2},"routes":{"ask":["apple/system"]}}"#,
        #"{"schema":1,"future":1e9999,"routes":{"ask":["apple/system"]}}"#,
    ]
    for text in texts {
        let library = try temporaryLibrary()
        defer { try? FileManager.default.removeItem(at: library.support) }
        try Data(text.utf8).write(to: library.userConfigURL)
        #expect(try library.loadCatalog().userLayer == .applied, "\(text)")
    }
}

// The repeated-key check against known answers: random objects with look-alike, escaped and astral keys,
// some with a repeat, written in every encoding.
@Test func repeatedKeyDetectionMatchesKnownAnswers() throws {
    var rng = SplitMix(seed: 0x5EED)
    let pool: [[UInt32]] = [[0x61], [0x62], [0xE9], [0x65, 0x301], [0x122], [0x1F600], [], [0x22, 0x5C], [0x7B, 0x2C, 0x3A, 0x7D]]
    var checked = 0
    for _ in 0..<600 {
        var truth = false
        let text = object(depth: 0, rng: &rng, pool: pool, repeated: &truth)
        for encoding in encodings {
            guard let decoded = AssistantLibrary.decodedText(encoded(text, encoding)) else {
                Issue.record("\(encoding) could not be decoded: \(text)"); continue
            }
            #expect((AssistantLibrary.repeatedKey(in: decoded) != nil) == truth, "\(encoding): \(text)")
            checked += 1
        }
    }
    #expect(checked == 600 * encodings.count)
}

private struct SplitMix {
    var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E3779B97F4A7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
        return z ^ (z >> 31)
    }
    mutating func below(_ n: Int) -> Int { Int(next() % UInt64(n)) }
}

/// A JSON string for these scalars, each written literally or as an escape at random.
private func jsonString(_ scalars: [UInt32], rng: inout SplitMix) -> String {
    var out = "\""
    for s in scalars {
        let mustEscape = s == 0x22 || s == 0x5C
        if mustEscape || rng.below(3) == 0 {
            if s > 0xFFFF {
                let v = s - 0x10000
                out += esc(0xD800 + (v >> 10)) + esc(0xDC00 + (v & 0x3FF))
            } else if mustEscape, rng.below(2) == 0 {
                out += "\\" + String(Character(Unicode.Scalar(s)!))
            } else {
                out += esc(s)
            }
        } else {
            out.unicodeScalars.append(Unicode.Scalar(s)!)
        }
    }
    return out + "\""
}

private func object(depth: Int, rng: inout SplitMix, pool: [[UInt32]], repeated: inout Bool) -> String {
    var keys: [[UInt32]] = []
    for _ in 0..<rng.below(5) {
        let key = pool[rng.below(pool.count)]
        if keys.contains(key) { repeated = true }
        keys.append(key)
    }
    let members = keys.map { key -> String in
        let value: String
        switch depth < 3 ? rng.below(4) : 0 {
        case 1: value = object(depth: depth + 1, rng: &rng, pool: pool, repeated: &repeated)
        case 2: value = "[" + object(depth: depth + 1, rng: &rng, pool: pool, repeated: &repeated) + ",\"{x,\\\"}\"]"
        case 3: value = jsonString(pool[rng.below(pool.count)], rng: &rng)
        default: value = String(rng.below(100))
        }
        return jsonString(key, rng: &rng) + (rng.below(2) == 0 ? ":" : " : ") + value
    }
    return "{" + members.joined(separator: rng.below(2) == 0 ? "," : ",\n ") + "}"
}

// Apple's JSON is checked with the strict parser.
@Test(arguments: [#"{"ok":true,}"#, #"{"a":1,"a":2}"#, #"{"a":1} trailing"#, "[1]", "42"])
func appleJSONMustBeAStrictObject(text: String) {
    #expect(throws: ModelError.invalidResponse) { try AppleOnDeviceProvider.validatedJSON(text) }
}

@Test func appleJSONAcceptsAStrictObject() throws {
    #expect(try AppleOnDeviceProvider.validatedJSON(#"{"ok": true, "n": [1, 2]}"#) == #"{"ok": true, "n": [1, 2]}"#)
}

// Two saves at once for different features both survive.
@Test func concurrentRouteSavesKeepBothEdits() async throws {
    for _ in 0..<12 {
        let library = try temporaryLibrary()
        defer { try? FileManager.default.removeItem(at: library.support) }
        try Data(#"{"schema":1}"#.utf8).write(to: library.userConfigURL)
        let route = [ref("apple/system")]
        await withTaskGroup(of: Void.self) { group in
            group.addTask { try? library.saveRoute(route, for: .ask) }
            group.addTask { try? library.saveRoute(route, for: .suggestions) }
        }
        let routes = try ConfigRules.decode(try Data(contentsOf: library.userConfigURL), layer: "user").routes
        #expect(routes?["ask"] == ["apple/system"])
        #expect(routes?["suggestions"] == ["apple/system"])
    }
}
