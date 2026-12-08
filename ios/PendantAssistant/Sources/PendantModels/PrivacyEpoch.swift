import Foundation

/// One counter for everything a privacy answer depends on (docs/keeper-ai-design.md §11).
///
/// Every write that can change whether text may leave advances it synchronously, at the write itself:
/// the transcript store at each transcript's JSON write (before any projection work), Assistant
/// Library at each write of the Private marks, `PendingPrivateMarks` at each hold added or removed,
/// `ArchivePageIndex` whenever the scan it accepts changes, and the archive at each page it commits,
/// at unlock and lock, at reindexing and at storage maintenance. A hand-off or Shortcuts payload
/// records the value before its text is read; the last check before the text is handed to another app
/// is one synchronous comparison with the value now (`HandoffComposer.isCurrent`). Any change since,
/// however it interleaves with the asynchronous checks, refuses the text.
///
/// Keeper uses `shared` throughout. It is per process: the Shortcuts actions run in Keeper's own
/// process today. A Shortcuts extension in another process would need a shared counter (for example in
/// the app group's files) instead. Tests use their own instance, so parallel tests never see each
/// other's writes.
public final class PrivacyEpoch: @unchecked Sendable {
    /// Keeper's epoch. Every writer and every check in the app uses this one.
    public static let shared = PrivacyEpoch()

    private let lock = NSLock()
    private var count: UInt64 = 0

    public init() {}

    /// The value now. Read without suspending, so a check and a hand-over can have nothing between them.
    public var value: UInt64 { lock.withLock { count } }

    /// Call at a write that can change a privacy answer, before and, where a write can be seen half
    /// done, after it.
    public func advance() {
        lock.withLock { count &+= 1 }
    }
}
