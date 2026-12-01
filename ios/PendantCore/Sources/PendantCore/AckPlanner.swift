import Foundation

/// Offline validation for one synthetic trial. Only the archive can authorize a write.
enum AckPlanner {
    static let statusLifetime: Duration = .seconds(5)
    static let authorizationLifetime: Duration = .seconds(30)
    static let receiptLifetime: Duration = .seconds(300)

    /// The trusted connection owner supplies this from the correlated status response.
    struct Status {
        let scope: PageScope
        let state: StorageState
        let connectionID: UUID
        let requestID: UUID
        let receivedAt: ContinuousClock.Instant
    }

    struct UnfilteredDownload {
        let connectionID: UUID
        let requestID: UUID
        let startedAt: ContinuousClock.Instant
        let stoppedAt: ContinuousClock.Instant
        // The transport supplies all deliveries from the batch, including unexpected pages.
        let pages: [Data]
    }

    typealias Download = (_ connection: UUID, _ request: UUID) throws -> UnfilteredDownload

    struct TrialConfiguration {
        var firmwareWindowStabilityVerified = false
    }

    struct Intent: Codable, Equatable {
        struct OfflineBackupAttestation: Codable, Equatable {
            let destinationID: UUID
            let attestedAt: Date
        }

        struct Proof: Codable, Equatable {
            let connectionID: UUID
            let statusRequestID: UUID
            let suffixHashes: [UInt32: String]
            // Optional to preserve read-only reconciliation of earlier journal versions.
            var receiptHash: String? = nil
            var captureRequestID: UUID? = nil
            var readBackPath: String? = nil
            var offlineBackupAttestation: OfflineBackupAttestation? = nil
        }

        let scope: PageScope
        let oldest: UInt32
        let newest: UInt32
        let upTo: UInt32
        let freePages: UInt64
        let totalPages: UInt64
        // The earlier rehearsal's journals remain readable but lack reconciliation evidence.
        let proof: Proof?

        var reclaimedPages: UInt64 { UInt64(upTo) - UInt64(oldest) + 1 }

        var isValid: Bool {
            guard (try? PageScope(device: scope.device, session: scope.session, epoch: scope.epoch)) != nil,
                  oldest <= upTo, upTo < newest, Self.hasConsistentCount(oldest: oldest, newest: newest,
                                                                         free: freePages, total: totalPages) else { return false }
            guard let proof else { return true }
            return (proof.receiptHash.map(Self.isSHA256) ?? true) &&
                UInt64(proof.suffixHashes.count) == UInt64(newest) - UInt64(upTo) &&
                proof.suffixHashes.allSatisfy { index, hash in
                    index > upTo && index <= newest && Self.isSHA256(hash)
                }
        }

        private static func isSHA256(_ hash: String) -> Bool {
            hash.utf8.count == 64 && hash.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
        }

        static func hasConsistentCount(oldest: UInt32, newest: UInt32, free: UInt64, total: UInt64) -> Bool {
            // Counter and index types: pendant-cli@5e0eace94042096a74944861cc4d60060cd3aa8f proto/server.proto:291-297.
            // UNVERIFIED on firmware: the trial requires one occupied slot per reported index.
            oldest <= newest && newest <= UInt32(Int32.max) && total <= UInt64(UInt32.max) &&
                free <= total && total - free == UInt64(newest) - UInt64(oldest) + 1
        }
    }

    enum TrialState: Equatable {
        case none, pending(Intent), confirmed(Intent), abandoned(Intent)
    }

    enum Refusal: Error, Equatable {
        case invalidRange, scopeMismatch, inconsistentPageCount, windowMismatch
        case boundary(AckBoundary.Block), incompleteBoundary, missingSuffix(UInt32)
        case receiptUnavailable, ownerBackupAttestationRequired, captureMismatch, firmwareWindowStabilityUnverified
        case staleStatus, statusCorrelationMismatch, statusChanged
        case trialAlreadyRecorded, noPendingTrial, authorizationUnavailable, authorizationExpired, unexpectedObservation
    }

    static func validate(_ before: Status, through: UInt32, now: ContinuousClock.Instant) throws {
        try checkFreshness(before, now: now)
        let state = before.state
        guard state.oldest <= through, through < state.newest else { throw Refusal.invalidRange }
        guard before.scope.session == state.session else { throw Refusal.scopeMismatch }
        guard Intent.hasConsistentCount(oldest: state.oldest, newest: state.newest,
                                        free: state.freePages, total: state.totalPages) else { throw Refusal.inconsistentPageCount }
    }

    static func checkFreshness(_ status: Status, now: ContinuousClock.Instant) throws {
        guard status.receivedAt <= now, status.receivedAt.duration(to: now) <= statusLifetime else {
            throw Refusal.staleStatus
        }
    }

    static func checkAfterStatus(_ after: Status, against intent: Intent) throws {
        // UNVERIFIED on firmware: exact reclamation and unchanged remaining storage are required.
        let state = after.state
        guard let proof = intent.proof, after.requestID != proof.statusRequestID,
              after.scope == intent.scope, state.session == intent.scope.session,
              state.oldest == intent.upTo + 1, state.newest == intent.newest,
              state.totalPages == intent.totalPages, state.freePages == intent.freePages + intent.reclaimedPages else {
            throw Refusal.unexpectedObservation
        }
    }

    static func checkRedelivery(_ pages: [Data], against intent: Intent) throws {
        guard let expected = intent.proof?.suffixHashes,
              matchesDownload(pages, session: intent.scope.session, count: expected.count, hash: { expected[$0] }) else {
            throw Refusal.unexpectedObservation
        }
    }

    static func matchesDownload(_ pages: [Data], session: UInt32, count: Int, hash: (UInt32) -> String?) -> Bool {
        guard pages.count == count else { return false }
        var seen: Set<UInt32> = []
        for bytes in pages {
            let page = FlashPage(storageBuffer: bytes)
            guard let index = page.index, page.session == session, seen.insert(index).inserted,
                  hash(index) == SHA256.hex(bytes) else { return false }
        }
        return true
    }
}
