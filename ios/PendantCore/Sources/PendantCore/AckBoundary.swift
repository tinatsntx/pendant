import Foundation

public struct AckBoundary {
    /// Unforgeable through the public API; no Codable or public initializer.
    public struct Token {
        public let scope: PageScope
        public let oldest: UInt32
        public let upTo: UInt32
        fileprivate init(scope: PageScope, oldest: UInt32, upTo: UInt32) {
            self.scope = scope; self.oldest = oldest; self.upTo = upTo
        }
    }
    public enum Block: Equatable {
        case missing(UInt32), unsafePage(UInt32, PageClassification), backupUnavailable(UInt32)
        case integrity(UInt32), wrapOrInvalidRange, storageFailure
    }
    public let token: Token?
    public let blockedBy: Block?

    static func evaluate(scope: PageScope, oldest: UInt32, newest: UInt32,
                         entries: [LedgerEntry], verify: (LedgerEntry) throws -> Void) -> AckBoundary {
        // UNVERIFIED: neither pinned implementation establishes wrap semantics. Never
        // cross a decreasing range; require a fresh externally established epoch.
        guard oldest <= newest else { return AckBoundary(token: nil, blockedBy: .wrapOrInvalidRange) }
        var records: [UInt32: LedgerEntry] = [:]
        for entry in entries where entry.scope == scope { records[entry.index] = entry }
        var last: UInt32?
        var blocked: Block?
        var cursor = oldest
        while true {
            guard let entry = records[cursor] else { blocked = .missing(cursor); break }
            guard entry.verified, entry.ackable, entry.classification == .audio else {
                blocked = .unsafePage(cursor, entry.classification); break
            }
            guard entry.backupVerified else { blocked = .backupUnavailable(cursor); break }
            do { try verify(entry) } catch { blocked = .integrity(cursor); break }
            last = cursor
            if cursor == newest { break }
            cursor += 1 // Proven <= newest <= UInt32.max; never wraps.
        }
        return AckBoundary(token: last.map { Token(scope: scope, oldest: oldest, upTo: $0) }, blockedBy: blocked)
    }

    static var failed: AckBoundary { AckBoundary(token: nil, blockedBy: .storageFailure) }
}
