import Foundation

public struct ExportReceipt: Codable, Equatable, Sendable {
    public struct Destination: Codable, Equatable, Sendable {
        public let id: UUID
        /// Time of destination read-back, as whole UTC seconds since the Unix epoch.
        public let verifiedAt: Int64
        /// Lowercase SHA-256 keyed by canonical decimal page index.
        public let pageHashes: [String: String]

        public init(id: UUID, verifiedAt: Int64, pageHashes: [String: String]) {
            self.id = id
            self.verifiedAt = verifiedAt
            self.pageHashes = pageHashes
        }

    }

    public let version: Int
    public let scope: PageScope
    public let firstIndex: UInt32
    public let lastIndex: UInt32
    public let rangeHash: String
    public let destination: Destination?

    public init(version: Int = 1, scope: PageScope, firstIndex: UInt32, lastIndex: UInt32, rangeHash: String,
                destination: Destination? = nil) {
        self.version = version
        self.scope = scope
        self.firstIndex = firstIndex
        self.lastIndex = lastIndex
        self.rangeHash = rangeHash
        self.destination = destination
    }

    // The PC must derive the same chain from verified raw pages on its destination drive.
    // All strings are UTF-8, hashes are lowercase hex, and numbers are decimal.
    static func start(_ scope: PageScope, first: UInt32, last: UInt32) -> String {
        SHA256.hex(Data("pendant-raw-receipt-v1\n\(scope.directoryName)\n\(first)\n\(last)\n".utf8))
    }

    static func extend(_ digest: String, index: UInt32, sha256: String) -> String {
        SHA256.hex(Data("\(digest)\n\(index)\n\(sha256)\n".utf8))
    }
}
