import Foundation

/// One server-sent event.
public struct ServerSentEvent: Sendable, Equatable {
    /// The `event:` field, or nil for the default "message" type.
    public var event: String?
    /// The `data:` lines joined with line feeds.
    public var data: String

    public init(event: String? = nil, data: String) {
        self.event = event
        self.data = data
    }
}

/// A hand-written, incremental parser for `text/event-stream` (§3.2).
///
/// It works on bytes, not lines of text: chunks can split anywhere, including inside a CR LF pair
/// or a multibyte character, and blank lines (event boundaries) are kept. A line is decoded as UTF-8
/// only once all of its bytes have arrived.
public struct ServerSentEventParser: Sendable {
    /// A single line longer than this is treated as a broken stream.
    public static let maximumLineBytes = 4 << 20
    /// An event whose `data:` lines add up to more than this is treated as a broken stream, however
    /// many lines it is split into.
    public static let maximumEventBytes = 4 << 20

    private var line: [UInt8] = []
    private var afterCR = false
    private var atStart = true
    private var eventType: String?
    private var dataLines: [String] = []
    private var dataBytes = 0
    private var hasData = false

    public init() {}

    public enum ParseError: Error, Equatable { case lineTooLong, eventTooLarge }

    /// Feeds a chunk and returns every event it completed. A chunk can complete any number of
    /// events, so the network adapters use `next(in:from:)`, which hands over one at a time.
    public mutating func feed<Bytes: Sequence>(_ bytes: Bytes) throws -> [ServerSentEvent] where Bytes.Element == UInt8 {
        var events: [ServerSentEvent] = []
        for byte in bytes {
            if let event = try consume(byte) { events.append(event) }
        }
        return events
    }

    /// Reads `bytes` from `index` up to and including the byte that completes the next event, and
    /// returns that event with `index` just past it. Returns nil with `index` at the end when the
    /// rest of the chunk completes no event. However many events a chunk holds, at most one exists
    /// at a time, so a caller that forwards each before asking for the next holds no more.
    public mutating func next<Bytes: Collection>(in bytes: Bytes, from index: inout Bytes.Index) throws -> ServerSentEvent?
        where Bytes.Element == UInt8 {
        while index < bytes.endIndex {
            let byte = bytes[index]
            bytes.formIndex(after: &index)
            if let event = try consume(byte) { return event }
        }
        return nil
    }

    private mutating func consume(_ byte: UInt8) throws -> ServerSentEvent? {
        if afterCR {
            afterCR = false
            if byte == 0x0A { return nil }   // the LF of a CR LF pair split across bytes or chunks
        }
        switch byte {
        case 0x0D:
            afterCR = true
            return try endLine()
        case 0x0A:
            return try endLine()
        default:
            line.append(byte)
            if line.count > Self.maximumLineBytes { throw ParseError.lineTooLong }
            return nil
        }
    }

    /// True when bytes or fields are pending that no blank line has closed. The stream ended mid-event,
    /// and that event is dropped, as the SSE rules say.
    public var hasPartialEvent: Bool { !line.isEmpty || hasData || eventType != nil }

    private mutating func endLine() throws -> ServerSentEvent? {
        var bytes = line
        line.removeAll(keepingCapacity: true)
        if atStart {
            atStart = false
            if bytes.starts(with: [0xEF, 0xBB, 0xBF]) { bytes.removeFirst(3) }
        }
        guard !bytes.isEmpty else { return dispatch() }
        let text = String(decoding: bytes, as: UTF8.self)
        if text.hasPrefix(":") { return nil }   // a comment, such as a keep-alive
        let field: Substring, value: Substring
        if let colon = text.firstIndex(of: ":") {
            field = text[..<colon]
            var rest = text[text.index(after: colon)...]
            if rest.hasPrefix(" ") { rest = rest.dropFirst() }
            value = rest
        } else {
            field = Substring(text)
            value = ""
        }
        switch field {
        case "event": eventType = String(value)
        case "data":
            // Each line after the first adds the line feed that joins it.
            dataBytes += value.utf8.count + (hasData ? 1 : 0)
            if dataBytes > Self.maximumEventBytes { throw ParseError.eventTooLarge }
            dataLines.append(String(value))
            hasData = true
        default: break   // id and retry are not used
        }
        return nil
    }

    private mutating func dispatch() -> ServerSentEvent? {
        defer {
            eventType = nil
            dataLines.removeAll()
            dataBytes = 0
            hasData = false
        }
        guard hasData else { return nil }
        return ServerSentEvent(event: eventType.flatMap { $0.isEmpty ? nil : $0 }, data: dataLines.joined(separator: "\n"))
    }
}
