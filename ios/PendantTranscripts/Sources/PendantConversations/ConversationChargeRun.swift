import Foundation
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
public enum ConversationChargeRun {
    /// Charging runs asked for in a row by card steps that stored nothing.
    public static let retryLimit = 3

    /// Runs the card step after transcription and asks for another charging run when the cards need one.
    @MainActor
    @discardableResult
    public static func perform(afterTranscription transcriptionError: (any Error)?, deadline: Date, now: Date = Date(),
                               store: TranscriptStore, retries: ConversationRetries,
                               run: @MainActor (ConversationProgress) async throws -> ConversationRunOutcome,
                               request: @MainActor () throws -> Void) async -> ConversationChargeStep {
        guard !(transcriptionError is CancellationError), !Task.isCancelled else { return .skipped }
        let progress = ConversationProgress()
        do {
            let outcome = try await run(progress)
            guard outcome.needsAnotherRun else { return .finished }
            try request()
            return .rescheduled
        } catch is CancellationError {
            return .waiting
        } catch {
            try? request()
            return .rescheduled
        }
    }
}
