import Foundation

/// Offline planning for one synthetic trial. The archive owns the durable trial state.
enum AckPlanner {
    struct Intent: Codable, Equatable {
        let scope: PageScope
        let oldest: UInt32
        let newest: UInt32
        let upTo: UInt32
        let freePages: UInt64
        let totalPages: UInt64

        var reclaimedPages: UInt64 { UInt64(upTo) - UInt64(oldest) + 1 }

        var isValid: Bool {
            // Index and counter types match pendant-cli@5e0eace94042096a74944861cc4d60060cd3aa8f
            // proto/server.proto:291-297 and the existing StorageState parser.
            oldest <= upTo && upTo < newest && newest <= UInt32(Int32.max) &&
                totalPages <= UInt64(UInt32.max) && freePages <= totalPages &&
                totalPages - freePages == UInt64(newest) - UInt64(oldest) + 1
        }
    }

    enum TrialState: Equatable {
        case none, pending(Intent), confirmed(Intent)
    }

    struct Plan {
        let intent: Intent
        let token: AckBoundary.Token

        fileprivate init(intent: Intent, token: AckBoundary.Token) {
            self.intent = intent
            self.token = token
        }
    }

    enum Refusal: Error, Equatable {
        case invalidRange, scopeMismatch, inconsistentPageCount, windowMismatch
        case boundary(AckBoundary.Block), incompleteBoundary
        case trialAlreadyRecorded, noPendingTrial, unexpectedObservation
    }

    static func plan(archive: Archive, scope: PageScope, before: StorageState,
                     syntheticWindow: ClosedRange<UInt32>, through: UInt32) throws -> Plan {
        guard before.oldest <= through, through < before.newest else { throw Refusal.invalidRange }
        guard scope.session == before.session else { throw Refusal.scopeMismatch }
        // UNVERIFIED on firmware: a quiescent clean window should occupy one slot per
        // reported index. A count discrepancy blocks the trial even with a complete archive.
        let intent = Intent(scope: scope, oldest: before.oldest, newest: before.newest,
                            upTo: through, freePages: before.freePages, totalPages: before.totalPages)
        guard intent.isValid else { throw Refusal.inconsistentPageCount }
        let token = try reverify(intent, in: archive)
        guard syntheticWindow == before.oldest...before.newest else { throw Refusal.windowMismatch }
        return Plan(intent: intent, token: token)
    }

    static func reverify(_ intent: Intent, in archive: Archive) throws -> AckBoundary.Token {
        let boundary = archive.reverifyBoundary(scope: intent.scope, oldest: intent.oldest, newest: intent.upTo)
        if let block = boundary.blockedBy { throw Refusal.boundary(block) }
        guard let token = boundary.token, token.upTo == intent.upTo else { throw Refusal.incompleteBoundary }
        return token
    }

    static func checkObservation(_ intent: Intent, scope: PageScope, after: StorageState,
                                 redelivered: Set<UInt32>) throws {
        // UNVERIFIED on firmware: exact reclamation and an unchanged suffix are the
        // synthetic acceptance criteria. Any other observation leaves the trial pending.
        let firstRemaining = intent.upTo + 1
        guard scope == intent.scope, after.session == scope.session,
              after.oldest == firstRemaining, after.newest == intent.newest,
              after.totalPages == intent.totalPages, after.freePages == intent.freePages + intent.reclaimedPages,
              UInt64(redelivered.count) == UInt64(intent.newest) - UInt64(intent.upTo),
              redelivered.allSatisfy({ (firstRemaining...intent.newest).contains($0) }) else {
            throw Refusal.unexpectedObservation
        }
    }
}
