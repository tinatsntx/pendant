import Foundation

/// The one way Keeper reads a JSON file this release adds or newly reads (docs/keeper-ai-design.md §11):
/// the Private marks, the Shortcuts settings, the AI notes, the usage ledger and the activity log.
///
/// Swift 6.0's `JSONDecoder` (FoundationEssentials) reaches a `try!` on some malformed input, such as a
/// key with an escape JSON does not allow, and nothing can catch that. So the bytes are checked first,
/// and the decoder is given exactly the bytes that were checked:
/// 1. UTF-8 only. A UTF-8 byte-order mark is removed. A UTF-16 or UTF-32 byte-order mark, a NUL byte, or
///    anything that is not valid UTF-8 is refused, so the check and the decoder can never read the same
///    bytes as different text.
/// 2. A strict scan of the whole text: every string's escapes (`AssistantLibrary.stringEscapeProblem`),
///    surrogates in pairs, no raw control character in a string, and no key named twice in one object.
/// A refused file is never decoded; each caller applies its own fail-closed default (for the marks,
/// every recording is Private; for the usage ledger, paid models are paused).
public enum SafeJSON {
    public struct Refusal: Error, Sendable, Equatable, CustomStringConvertible {
        public let reason: String
        public var description: String { reason }
    }

    /// The bytes to hand to `JSONDecoder`, or why the file is refused.
    public static func checked(_ data: Data) throws -> Data {
        var bytes = [UInt8](data)
        if bytes.starts(with: [0xEF, 0xBB, 0xBF]) { bytes.removeFirst(3) }
        if bytes.starts(with: [0xFE, 0xFF]) || bytes.starts(with: [0xFF, 0xFE]) || bytes.starts(with: [0x00, 0x00, 0xFE, 0xFF]) {
            throw Refusal(reason: "It is not UTF-8: it starts with a UTF-16 or UTF-32 byte-order mark.")
        }
        if bytes.contains(0) { throw Refusal(reason: "It holds a NUL byte, so it is not UTF-8 JSON.") }
        let text = String(decoding: bytes, as: UTF8.self)
        // Invalid UTF-8 decodes with replacement characters, so it does not encode back to the same bytes.
        guard Array(text.utf8) == bytes else { throw Refusal(reason: "It is not valid UTF-8.") }
        if text.unicodeScalars.first == "\u{FEFF}" { throw Refusal(reason: "It starts with a second byte-order mark.") }
        if let problem = AssistantLibrary.stringEscapeProblem(in: text) { throw Refusal(reason: problem) }
        if AssistantLibrary.hasRawControlCharacter(in: text) {
            throw Refusal(reason: "A string holds a control character JSON allows only escaped.")
        }
        if let key = AssistantLibrary.repeatedKey(in: text) {
            throw Refusal(reason: "The key \"\(key)\" appears more than once in one object.")
        }
        return Data(bytes)
    }

    /// Why a file is refused, or nil when it may be decoded.
    public static func problem(_ data: Data) -> String? {
        do { _ = try checked(data); return nil } catch let refusal as Refusal { return refusal.reason } catch { return "It could not be checked." }
    }

    /// Checks the bytes, then decodes exactly the checked bytes.
    public static func decode<T: Decodable>(_ type: T.Type, from data: Data, using decoder: JSONDecoder = JSONDecoder()) throws -> T {
        try decoder.decode(type, from: checked(data))
    }
}
