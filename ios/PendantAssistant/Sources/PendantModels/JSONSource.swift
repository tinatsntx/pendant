import Foundation

/// A JSON text kept exactly as written, so Keeper can change one value in an owner's file and
/// leave every other byte alone.
///
/// The parser follows RFC 8259 strictly and accepts UTF-8 only (a leading byte-order mark is
/// skipped and kept). It records the byte range of every value and member. It refuses an object
/// that repeats a key, because another reader may keep either value and Keeper cannot tell which
/// one the owner meant.
///
/// `exact` gives a comparison form that loses nothing: number literals stay as their text, and
/// strings are compared scalar by scalar, not by Swift's canonical equivalence.
struct JSONSource {
    let bytes: [UInt8]
    let root: Node

    struct Node {
        var range: Range<Int>
        var value: Value
    }

    struct Member {
        var key: String
        /// From the opening quote of the key to the end of the value.
        var range: Range<Int>
        var node: Node
    }

    indirect enum Value {
        /// A number, `true`, `false` or `null`, as written.
        case literal(String)
        case string([Unicode.Scalar])
        case array([Node])
        /// The range of the object's opening brace is `Node.range.lowerBound`.
        case object([Member])
    }

    /// A value compared without loss.
    indirect enum Exact: Equatable {
        case literal(String)
        case string([UInt32])
        case array([Exact])
        case object([String: Exact])
    }

    struct ParseError: Error, Equatable {
        var message: String
    }

    /// Settings files nest a few levels deep. A deeper file is refused rather than risk the stack.
    static let maximumDepth = 64

    init(_ data: Data) throws {
        bytes = Array(data)
        var parser = Parser(bytes: bytes)
        if bytes.starts(with: [0xEF, 0xBB, 0xBF]) { parser.index = 3 }
        parser.skipWhitespace()
        root = try parser.value(depth: 0)
        parser.skipWhitespace()
        guard parser.index == bytes.count else { throw ParseError(message: "There is text after the JSON value.") }
    }

    var exact: Exact { Self.exact(root.value) }

    static func exact(_ value: Value) -> Exact {
        switch value {
        case .literal(let text): .literal(text)
        case .string(let scalars): .string(scalars.map(\.value))
        case .array(let nodes): .array(nodes.map { exact($0.value) })
        case .object(let members):
            .object(Dictionary(uniqueKeysWithValues: members.map { ($0.key, exact($0.node.value)) }))
        }
    }

    // MARK: Edits

    /// The text with the value at `path` replaced by `json`, or added if it is missing. Objects
    /// missing along the path are created. Every byte outside the replaced value is kept.
    func setting(_ path: [String], to json: String) throws -> Data {
        precondition(!path.isEmpty)
        var node = root
        for (depth, key) in path.enumerated() {
            guard case .object(let members) = node.value else {
                throw ParseError(message: "\(path[..<depth].joined(separator: ".")) is not an object.")
            }
            if let member = members.first(where: { $0.key == key }) {
                node = member.node
                continue
            }
            // Build the rest of the path inside out and add it to this object.
            var text = json
            for missing in path[(depth + 1)...].reversed() { text = "{\(Self.quoted(missing)): \(text)}" }
            return splice(insertMember(Self.quoted(key) + ": " + text, into: node, members: members))
        }
        return splice((node.range, Array(json.utf8)))
    }

    /// The text with the member at `path` removed, with its comma. When that leaves an object
    /// empty, the object's own member is removed too, up to the top level. Returns nil when
    /// there is no such member.
    func removing(_ path: [String]) throws -> Data? {
        precondition(!path.isEmpty)
        var chain: [(node: Node, members: [Member], index: Int)] = []
        var node = root
        for key in path {
            guard case .object(let members) = node.value, let index = members.firstIndex(where: { $0.key == key }) else {
                return nil
            }
            chain.append((node, members, index))
            node = members[index].node
        }
        // Drop the deepest member whose object would keep other members, or the top-level one.
        var level = chain.count - 1
        while level > 0, chain[level].members.count == 1 { level -= 1 }
        let (_, members, index) = chain[level]
        let range: Range<Int>
        if members.count == 1 {
            range = members[0].range
        } else if index > 0 {
            range = members[index - 1].range.upperBound..<members[index].range.upperBound
        } else {
            range = members[0].range.lowerBound..<members[1].range.lowerBound
        }
        return splice((range, []))
    }

    private func insertMember(_ text: String, into object: Node, members: [Member]) -> (Range<Int>, [UInt8]) {
        guard let last = members.last else {
            let at = object.range.lowerBound + 1
            return (at..<at, Array(text.utf8))
        }
        // Reuse the whitespace in front of the last member, so a pretty file stays pretty.
        let gapStart = members.count > 1 ? members[members.count - 2].range.upperBound : object.range.lowerBound + 1
        // Only the whitespace after the comma or brace, whatever came before it.
        var start = last.range.lowerBound
        while start > gapStart, [0x20, 0x0A, 0x09, 0x0D].contains(bytes[start - 1]) { start -= 1 }
        var gap = bytes[start..<last.range.lowerBound]
        if !gap.contains(0x0A) { gap = [0x20] }
        let at = last.range.upperBound
        return (at..<at, [UInt8](",".utf8) + Array(gap) + Array(text.utf8))
    }

    private func splice(_ edit: (Range<Int>, [UInt8])) -> Data {
        var result = bytes
        result.replaceSubrange(edit.0, with: edit.1)
        return Data(result)
    }

    /// A JSON string literal for `text`, with slashes left as they are.
    static func quoted(_ text: String) -> String {
        var out = "\""
        for scalar in text.unicodeScalars {
            switch scalar {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            case _ where scalar.value < 0x20: out += String(format: "\\u%04x", scalar.value)
            default: out.unicodeScalars.append(scalar)
            }
        }
        return out + "\""
    }

    // MARK: Parser

    private struct Parser {
        let bytes: [UInt8]
        var index = 0

        mutating func skipWhitespace() {
            while index < bytes.count, [0x20, 0x09, 0x0A, 0x0D].contains(bytes[index]) { index += 1 }
        }

        func fail(_ message: String) -> ParseError {
            ParseError(message: "\(message) (byte \(index)).")
        }

        mutating func value(depth: Int) throws -> Node {
            guard depth < JSONSource.maximumDepth else { throw fail("The JSON is nested too deeply") }
            guard index < bytes.count else { throw fail("The JSON ends early") }
            let start = index
            switch bytes[index] {
            case UInt8(ascii: "{"):
                index += 1
                var members: [Member] = []
                var keys: Set<String> = []
                skipWhitespace()
                if index < bytes.count, bytes[index] == UInt8(ascii: "}") {
                    index += 1
                    return Node(range: start..<index, value: .object([]))
                }
                while true {
                    skipWhitespace()
                    let keyStart = index
                    guard index < bytes.count, bytes[index] == UInt8(ascii: "\"") else { throw fail("Expected a key") }
                    var key = String()
                    key.unicodeScalars.append(contentsOf: try string())
                    // Swift strings compare by canonical equivalence, as most readers' maps do, so keys
                    // that differ only in Unicode normalization count as repeated too.
                    guard keys.insert(key).inserted else {
                        throw ParseError(message: "The key \(JSONSource.quoted(key)) appears more than once in the same object.")
                    }
                    skipWhitespace()
                    guard index < bytes.count, bytes[index] == UInt8(ascii: ":") else { throw fail("Expected a colon") }
                    index += 1
                    skipWhitespace()
                    let node = try value(depth: depth + 1)
                    members.append(Member(key: key, range: keyStart..<node.range.upperBound, node: node))
                    skipWhitespace()
                    guard index < bytes.count else { throw fail("The JSON ends early") }
                    if bytes[index] == UInt8(ascii: ",") { index += 1; continue }
                    guard bytes[index] == UInt8(ascii: "}") else { throw fail("Expected a comma or closing brace") }
                    index += 1
                    return Node(range: start..<index, value: .object(members))
                }
            case UInt8(ascii: "["):
                index += 1
                var nodes: [Node] = []
                skipWhitespace()
                if index < bytes.count, bytes[index] == UInt8(ascii: "]") {
                    index += 1
                    return Node(range: start..<index, value: .array([]))
                }
                while true {
                    skipWhitespace()
                    nodes.append(try value(depth: depth + 1))
                    skipWhitespace()
                    guard index < bytes.count else { throw fail("The JSON ends early") }
                    if bytes[index] == UInt8(ascii: ",") { index += 1; continue }
                    guard bytes[index] == UInt8(ascii: "]") else { throw fail("Expected a comma or closing bracket") }
                    index += 1
                    return Node(range: start..<index, value: .array(nodes))
                }
            case UInt8(ascii: "\""):
                let scalars = try string()
                return Node(range: start..<index, value: .string(scalars))
            case UInt8(ascii: "t"): return try word("true")
            case UInt8(ascii: "f"): return try word("false")
            case UInt8(ascii: "n"): return try word("null")
            default:
                try number()
                return Node(range: start..<index, value: .literal(String(decoding: bytes[start..<index], as: UTF8.self)))
            }
        }

        mutating func word(_ text: String) throws -> Node {
            let start = index
            let expected = Array(text.utf8)
            guard bytes[index...].starts(with: expected) else { throw fail("Unexpected text") }
            index += expected.count
            return Node(range: start..<index, value: .literal(text))
        }

        /// -?(0|[1-9][0-9]*)(\.[0-9]+)?([eE][+-]?[0-9]+)?
        mutating func number() throws {
            func digit(_ i: Int) -> Bool { i < bytes.count && bytes[i] >= 0x30 && bytes[i] <= 0x39 }
            if index < bytes.count, bytes[index] == UInt8(ascii: "-") { index += 1 }
            guard digit(index) else { throw fail("Unexpected text") }
            if bytes[index] == 0x30 {
                index += 1
            } else {
                while digit(index) { index += 1 }
            }
            if index < bytes.count, bytes[index] == UInt8(ascii: ".") {
                index += 1
                guard digit(index) else { throw fail("A number has no digits after its decimal point") }
                while digit(index) { index += 1 }
            }
            if index < bytes.count, bytes[index] == UInt8(ascii: "e") || bytes[index] == UInt8(ascii: "E") {
                index += 1
                if index < bytes.count, bytes[index] == UInt8(ascii: "+") || bytes[index] == UInt8(ascii: "-") { index += 1 }
                guard digit(index) else { throw fail("A number has no digits in its exponent") }
                while digit(index) { index += 1 }
            }
        }

        /// Reads a string literal starting at its opening quote and returns its scalars.
        mutating func string() throws -> [Unicode.Scalar] {
            index += 1
            var scalars: [Unicode.Scalar] = []
            var run = index
            func flush(_ end: Int) throws {
                guard run < end else { return }
                guard let text = String(validating: bytes[run..<end], as: UTF8.self) else { throw fail("The file is not valid UTF-8") }
                scalars.append(contentsOf: text.unicodeScalars)
            }
            while true {
                guard index < bytes.count else { throw fail("A string is not closed") }
                let byte = bytes[index]
                if byte == UInt8(ascii: "\"") {
                    try flush(index)
                    index += 1
                    return scalars
                }
                guard byte >= 0x20 else { throw fail("A string contains a control character") }
                guard byte == UInt8(ascii: "\\") else { index += 1; continue }
                try flush(index)
                index += 1
                guard index < bytes.count else { throw fail("A string is not closed") }
                let escape = bytes[index]
                index += 1
                switch escape {
                case UInt8(ascii: "\""): scalars.append("\"")
                case UInt8(ascii: "\\"): scalars.append("\\")
                case UInt8(ascii: "/"): scalars.append("/")
                case UInt8(ascii: "b"): scalars.append("\u{08}")
                case UInt8(ascii: "f"): scalars.append("\u{0C}")
                case UInt8(ascii: "n"): scalars.append("\n")
                case UInt8(ascii: "r"): scalars.append("\r")
                case UInt8(ascii: "t"): scalars.append("\t")
                case UInt8(ascii: "u"):
                    let unit = try hex4()
                    if (0xD800..<0xDC00).contains(unit) {
                        guard bytes[index...].starts(with: Array("\\u".utf8)) else { throw fail("A string has an unpaired surrogate") }
                        index += 2
                        let low = try hex4()
                        guard (0xDC00..<0xE000).contains(low) else { throw fail("A string has an unpaired surrogate") }
                        scalars.append(Unicode.Scalar(0x10000 + ((unit - 0xD800) << 10) + (low - 0xDC00))!)
                    } else {
                        guard let scalar = Unicode.Scalar(unit) else { throw fail("A string has an unpaired surrogate") }
                        scalars.append(scalar)
                    }
                default:
                    throw fail("A string has an unknown escape")
                }
                run = index
            }
        }

        mutating func hex4() throws -> UInt32 {
            guard index + 4 <= bytes.count,
                  let value = UInt32(String(decoding: bytes[index..<index + 4], as: UTF8.self), radix: 16),
                  bytes[index..<index + 4].allSatisfy({ ($0 >= 0x30 && $0 <= 0x39) || ($0 | 0x20 >= 0x61 && $0 | 0x20 <= 0x66) })
            else { throw fail("A string has a bad \\u escape") }
            index += 4
            return value
        }
    }
}
