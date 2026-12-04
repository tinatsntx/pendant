import Foundation

/// Text kept for the screen, capped at `limit` UTF-8 bytes: the first part is kept, whole characters
/// only, and the rest is dropped and marked. AI settings keeps a test prompt's reply in one, so a
/// provider that streams without end cannot fill memory with it.
public struct BoundedText: Sendable, Equatable {
    /// The most of a test prompt's reply AI settings keeps: 4 KiB.
    public static let testReplyLimit = 4 << 10
    /// Shown after text that was cut short.
    public static let truncationMarker = "… (reply truncated)"

    public let limit: Int
    public private(set) var text = ""
    /// True once some text was dropped.
    public private(set) var isTruncated = false
    private var bytes = 0

    public init(limit: Int = BoundedText.testReplyLimit) {
        self.limit = max(0, limit)
    }

    public var isEmpty: Bool { text.isEmpty && !isTruncated }

    /// The text with `truncationMarker` after it when some was dropped.
    public var display: String { isTruncated ? text + Self.truncationMarker : text }

    /// Adds `more`, or as much of it as fits. Once anything is dropped, later text is dropped too.
    public mutating func append(_ more: String) {
        guard !isTruncated, !more.isEmpty else { return }
        let room = limit - bytes
        let count = more.utf8.count
        if count <= room {
            text += more
            bytes += count
            return
        }
        var used = 0
        var end = more.startIndex
        while end < more.endIndex {
            let next = more.index(after: end)
            let size = more[end..<next].utf8.count
            if used + size > room { break }
            used += size
            end = next
        }
        text += more[..<end]
        bytes += used
        isTruncated = true
    }
}
