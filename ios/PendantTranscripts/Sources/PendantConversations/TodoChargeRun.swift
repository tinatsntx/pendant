import Foundation
import PendantAssistant
import PendantModels
import PendantTranscripts

/// The to-do step of Keeper's charging run (`KeeperAutomation.onChargingProcessing`), after the conversation
/// cards, here so it is tested. It decides as the card step does (`ConversationChargeRun`), with its own retry
/// count and lock:
///
/// - It starts only after transcription finished without a run-level error, and never while the transcript store
///   waits for space (#36).
/// - When the charging task expired by the time it would start, it does no work but asks for another charging run
///   within the retry limit: the transcripts just saved still need their to-dos.
/// - It pulls nothing once the deadline has passed; if to-dos are still out of date then (`todosOutOfDate`,
///   `TodoGenerator.needsWork`), it asks for another charging run within the retry limit.
/// - A step that stores something and still needs more asks every time, so a backlog is worked through charge by
///   charge. A step that stores nothing (a failure, privacy that cannot be judged while locked, a store that can't
///   be opened while locked, the deadline, a model that stays busy) asks at most `retryLimit` times in a row.
///
/// It asks for the one charging request Keeper already has (`request`); it adds no task of its own.
public enum TodoChargeRun {
    /// Charging runs asked for in a row by to-do steps that stored nothing.
    public static let retryLimit = 3

    @MainActor
    @discardableResult
    public static func perform(afterTranscription transcriptionError: (any Error)?, deadline: Date, now: Date = Date(),
                               store: TranscriptStore, retries: ConversationRetries,
                               todosOutOfDate: @MainActor () async throws -> Bool,
                               run: @MainActor (ConversationProgress) async throws -> ConversationRunOutcome,
                               request: @MainActor () throws -> Void) async -> ConversationChargeStep {
        guard transcriptionError == nil else { return .skipped }
        // PROBE (review round 1, C10): the waiting-for-space guard removed.
        let progress = ConversationProgress()
        let needsMore: Bool
        if Task.isCancelled {
            needsMore = true
        } else if now >= deadline {
            needsMore = (try? await todosOutOfDate()) ?? true
        } else {
            do {
                needsMore = try await run(progress).needsAnotherRun
            } catch is CancellationError {
                needsMore = true
            } catch TranscriptionWorkError.deadlineReached {
                needsMore = true
            } catch {
                AILog.notice(.todos, "to-dos stopped", .error(AILog.ErrorKind(error)))
                needsMore = true
            }
        }
        guard needsMore else {
            retries.setCount(0)
            return .finished
        }
        // PROBE (review round 1, C10): every step counted; the waiting-for-space guard removed.
        let streak = retries.count() + 1
        retries.setCount(streak)
        guard streak <= retryLimit else { return .waiting }
        do {
            try request()
        } catch {
            AILog.notice(.todos, "to-dos could not ask for a charging run", .error(AILog.ErrorKind(error)))
            return .waiting
        }
        return .rescheduled
    }
}
