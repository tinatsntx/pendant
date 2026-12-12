import Foundation
import PendantAssistant
import PendantModels
import PendantTranscripts

/// The recap step of Keeper's charging run (`KeeperAutomation.onChargingProcessing`), after the to-dos, here so it
/// is tested. It decides as the to-do step does (`TodoChargeRun`), with its own retry count and lock, and one thing
/// more: before anything else, whatever happens after, it asks for the charging request of the next run due
/// (`queueNext`), so every wake queues the next one, with or without transcription work.
///
/// - It writes only after transcription finished without a run-level error, and never while the transcript store
///   waits for space (#36). Keeper opening catches up whatever a wake could not write.
/// - Past the deadline it writes nothing; if a due run is still missing or out of date then (`recapsOutOfDate`,
///   `RecapGenerator.needsWork`), it asks for another charging run within the retry limit.
/// - A step that stores something and still needs more asks every time; one that stores nothing asks at most
///   `retryLimit` times in a row.
///
/// It asks only for the one charging request Keeper already has; it adds no task of its own. It hands every entry
/// it made to `ready`, for the next slice's notification.
public enum RecapChargeRun {
    /// Charging runs asked for in a row by recap steps that stored nothing.
    public static let retryLimit = 3

    @MainActor
    @discardableResult
    public static func perform(afterTranscription transcriptionError: (any Error)?, deadline: Date, now: Date = Date(),
                               store: TranscriptStore, retries: ConversationRetries,
                               queueNext: @MainActor () async -> Void,
                               recapsOutOfDate: @MainActor () async throws -> Bool,
                               run: @MainActor (ConversationProgress) async throws -> RecapRunResult,
                               ready: @MainActor ([RecapReady]) -> Void,
                               request: @MainActor () throws -> Void) async -> ConversationChargeStep {
        await queueNext()
        guard transcriptionError == nil else { return .skipped }
        guard !(await store.isWaitingForSpace()) else { return .skipped }
        let progress = ConversationProgress()
        let needsMore: Bool
        if Task.isCancelled {
            needsMore = true
        } else if now >= deadline {
            needsMore = (try? await recapsOutOfDate()) ?? true
        } else {
            do {
                let result = try await run(progress)
                if !result.ready.isEmpty { ready(result.ready) }
                needsMore = result.outcome.needsAnotherRun
            } catch is CancellationError {
                needsMore = true
            } catch TranscriptionWorkError.deadlineReached {
                needsMore = true
            } catch {
                AILog.notice(.recaps, "recaps stopped", .error(AILog.ErrorKind(error)))
                needsMore = true
            }
        }
        guard needsMore else {
            retries.setCount(0)
            return .finished
        }
        let streak = progress.committed > 0 ? 0 : retries.count() + 1
        retries.setCount(streak)
        guard streak <= retryLimit, !(await store.isWaitingForSpace()) else { return .waiting }
        do {
            try request()
        } catch {
            AILog.notice(.recaps, "recaps could not ask for a charging run", .error(AILog.ErrorKind(error)))
            return .waiting
        }
        return .rescheduled
    }

    /// Keeper came to the foreground: every due run that is missing or out of date is written now, never announced.
    /// It never asks for a charging run; the next one due was queued when the schedules were saved or the last wake
    /// ran, and is queued again by the caller.
    @discardableResult
    public static func catchUp(run: @Sendable () async throws -> RecapRunResult) async -> RecapRunResult? {
        do {
            return try await run()
        } catch is CancellationError {
            return nil
        } catch {
            AILog.notice(.recaps, "recap catch-up stopped", .error(AILog.ErrorKind(error)))
            return nil
        }
    }
}
