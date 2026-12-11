import Foundation
import PendantModels
import PendantTranscripts

/// What the charging run's card step did.
public enum ConversationChargeStep: Sendable, Equatable {
    /// Card work did not start.
    case skipped
    /// The cards are up to date, or the run ended with nothing left to retry.
    case finished
    /// The step stopped early and asked for another charging run.
    case rescheduled
    /// The step stopped early and asked for no further run.
    case waiting
}

/// How many card steps in a row stopped early without storing anything, kept by the app between charging
/// runs (`ConversationChargeRun`).
public struct ConversationRetries {
    let count: @MainActor () -> Int
    let setCount: @MainActor (Int) -> Void

    public init(count: @escaping @MainActor () -> Int, setCount: @escaping @MainActor (Int) -> Void) {
        self.count = count
        self.setCount = setCount
    }
}

/// The card step of Keeper's charging run (`KeeperAutomation.onChargingProcessing`), here so it is tested.
///
/// - It starts only after transcription finished without a run-level error. Transcription records a
///   failure for one recording in its own queue and goes on, so any error that reaches here is run-level
///   (the deadline, another run, a full disk, a locked iPhone's missing permission), and card work would
///   only meet it again: it skips without asking for a run.
/// - When the charging task has expired by the time transcription finished, it does no card work but asks
///   for another charging run within the retry limit below, as an expiry during card work does: the
///   transcripts just saved still need their cards.
/// - It generates nothing once the deadline has passed. If cards are still out of date then
///   (`cardsOutOfDate`, `ConversationGenerator.needsWork`), it asks for another charging run within the
///   retry limit below, since transcription no longer needs one.
/// - It does no work and asks for no wake while the transcript store waits for space (#36).
/// - A step that stores something and still needs more asks for another charging run every time, so a
///   large backlog is worked through charge by charge. A step that stores nothing (a failure, an expired
///   BGProcessingTask, privacy that cannot be judged while locked, the deadline, a model that stays busy)
///   asks at most `retryLimit` times in a row; after that it waits for a charging run asked for by
///   something else, and the count starts again at the next step that stores something or finishes.
public enum ConversationChargeRun {
    /// Charging runs asked for in a row by card steps that stored nothing.
    public static let retryLimit = 3

    /// Runs the card step after transcription and asks for another charging run when the cards need one.
    @MainActor
    @discardableResult
    public static func perform(afterTranscription transcriptionError: (any Error)?, deadline: Date, now: Date = Date(),
                               store: TranscriptStore, retries: ConversationRetries,
                               cardsOutOfDate: @MainActor () async throws -> Bool,
                               run: @MainActor (ConversationProgress) async throws -> ConversationRunOutcome,
                               request: @MainActor () throws -> Void) async -> ConversationChargeStep {
        guard transcriptionError == nil else { return .skipped }
        guard !(await store.isWaitingForSpace()) else { return .skipped }
        let progress = ConversationProgress()
        let needsMore: Bool
        if Task.isCancelled {
            // Expired right after transcription: no card work now, but the new transcripts need their cards.
            needsMore = true
        } else if now >= deadline {
            // No generation past the deadline. Cards that are still out of date ask for a run, bounded below.
            needsMore = (try? await cardsOutOfDate()) ?? true
        } else {
            do {
                needsMore = try await run(progress).needsAnotherRun
            } catch is CancellationError {
                // The BGProcessingTask expired part way: ask again, as transcription does.
                needsMore = true
            } catch TranscriptionWorkError.deadlineReached {
                needsMore = true
            } catch {
                AILog.notice(.cards, "conversation cards stopped", .error(AILog.ErrorKind(error)))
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
            AILog.notice(.cards, "conversation cards could not ask for a charging run", .error(AILog.ErrorKind(error)))
            return .waiting
        }
        return .rescheduled
    }
}
