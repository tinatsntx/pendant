import Foundation

public struct AckBoundary {
    public struct Token {
        public let scope: PageScope
        public let oldest: UInt32
        public let upTo: UInt32
        fileprivate init(scope: PageScope, oldest: UInt32, upTo: UInt32) {
            self.scope = scope
            self.oldest = oldest
            self.upTo = upTo
        }
    }

    public enum Block: Equatable, Sendable {
        case missing(UInt32), unsafePage(UInt32, PageClassification), backupUnavailable(UInt32)
        case decodeUnverified(UInt32), integrity(UInt32), wrapOrInvalidRange, storageFailure, protectedData
    }

    public let token: Token?
    public let verifiedThrough: UInt32?
    public let blockedBy: Block?

    static let approvedNonAudioClasses: Set<PageClassification> = []

    static func evaluate(scope: PageScope, oldest: UInt32, newest: UInt32, checkpoint: UInt32?,
                         issueToken: Bool, check: (UInt32) throws -> Block?) rethrows -> AckBoundary {
        guard oldest <= newest else { return blocked(.wrapOrInvalidRange) }
        var last = checkpoint.map { min($0, newest) }
        var reason: Block?
        if last != newest {
            var cursor = last.map { $0 + 1 } ?? oldest
            while true {
                if let failure = try check(cursor) {
                    reason = failure
                    break
                }
                last = cursor
                if cursor == newest { break }
                cursor += 1
            }
        }
        let token = issueToken ? last.map { Token(scope: scope, oldest: oldest, upTo: $0) } : nil
        return AckBoundary(token: token, verifiedThrough: last, blockedBy: reason)
    }

    static func blocked(_ reason: Block) -> AckBoundary {
        AckBoundary(token: nil, verifiedThrough: nil, blockedBy: reason)
    }
}
