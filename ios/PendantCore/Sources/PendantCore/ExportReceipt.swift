import Foundation

public struct ExportReceipt: Codable, Equatable, Sendable {
    public struct Destination: Codable, Equatable, Sendable {
        public let id: UUID
        /// Time of destination read-back, as whole UTC seconds since the Unix epoch.
        public let verifiedAt: Int64
        /// Lowercase SHA-256 keyed by canonical decimal page index.
        public let pageHashes: [String: String]
        /// Volume identity and absolute destination path observed by the PC verifier.
        public let volumeIdentity: String?
        public let path: String?

        public init(id: UUID, verifiedAt: Int64, pageHashes: [String: String],
                    volumeIdentity: String? = nil, path: String? = nil) {
            self.id = id
            self.verifiedAt = verifiedAt
            self.pageHashes = pageHashes
            self.volumeIdentity = volumeIdentity
            self.path = path
        }
    }

    public let version: Int
    public let scope: PageScope
    public let firstIndex: UInt32
    public let lastIndex: UInt32
    public let rangeHash: String
    public let destination: Destination?
    public let challenge: UUID?
    public let authentication: String?

    public init(version: Int = 1, scope: PageScope, firstIndex: UInt32, lastIndex: UInt32, rangeHash: String,
                destination: Destination? = nil, challenge: UUID? = nil, authentication: String? = nil) {
        self.version = version
        self.scope = scope
        self.firstIndex = firstIndex
        self.lastIndex = lastIndex
        self.rangeHash = rangeHash
        self.destination = destination
        self.challenge = challenge
        self.authentication = authentication
    }

    static let durableVersion = 4

    static func authenticate(version: Int, destination: Destination, challenge: UUID, rangeHash: String, key: Data) -> String? {
        // Version 3 remains verifiable for read-only reconciliation of existing journals.
        guard version == 3 || version == durableVersion, key.count == 32,
              let volume = destination.volumeIdentity, let path = destination.path else { return nil }
        let fields = ["pendant-pc-receipt-v\(version)", challenge.uuidString.lowercased(), destination.id.uuidString.lowercased(),
                      String(destination.verifiedAt), volume, rangeHash, path, ""]
        return SHA256.hmacHex(Data(fields.joined(separator: "\n").utf8), key: key)
    }

    func isAuthenticated(with key: Data?) -> Bool {
        guard let key, let destination, let challenge, let authentication, authentication.utf8.count == 64,
              let expected = Self.authenticate(version: version, destination: destination, challenge: challenge,
                                               rangeHash: rangeHash, key: key)
        else { return false }
        return zip(authentication.utf8, expected.utf8).reduce(UInt8(0)) { $0 | ($1.0 ^ $1.1) } == 0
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
