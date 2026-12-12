import Foundation
import PendantModels

/// The model the charging run pulls to-dos with.
public protocol TodoModelSource: Sendable {
    /// The on-device model that would answer now, or nil when none can (iOS before 26, Apple Intelligence off,
    /// its assets not ready): the extractive engine pulls the to-dos then.
    func model() async -> ModelRef?
    /// The routed answer to `request`. Cancelling the consuming task stops the model.
    func stream(_ request: ModelRequest) -> AsyncThrowingStream<RoutedEvent, Error>
}

/// An answer that reported a model off the phone. It is never read.
public struct TodoModelLeftPhone: Error, Sendable, Equatable {
    public init() {}
}

/// To-dos' only model source in this build: the router, asked for feature `.reminders` in the background and
/// as for Private material, so only a model on this iPhone can be chosen (`ModelRouter` skips every off-phone
/// entry with `privateMaterial`, and with `backgroundNotAllowed` unless the feature allows off-phone use in the
/// background) and fallback never leaves the phone. Keeper builds it with the on-device adapters only
/// (`ModelRegistry.builtInFactories`) and `[.reminders: .onDeviceOnly]`. An answer that still reports a model
/// off the phone is stopped before its text is read (`TodoModelLeftPhone`).
public struct OnDeviceTodoModel: TodoModelSource {
    public let router: ModelRouter

    public init(router: ModelRouter) {
        self.router = router
    }

    /// Every to-do request: on device only, in the background, counted as Private.
    public static let context = RoutingContext(feature: .reminders, background: true, includesPrivateMaterial: true)

    public func model() async -> ModelRef? {
        await router.decide(Self.context).candidates.first(where: { $0.locality == .onDevice })?.ref
    }

    public func stream(_ request: ModelRequest) -> AsyncThrowingStream<RoutedEvent, Error> {
        let router = self.router
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    for try await event in router.stream(request, context: Self.context) {
                        if case .answeredBy(_, let locality) = event, locality != .onDevice { throw TodoModelLeftPhone() }
                        continuation.yield(event)
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

/// How asking the model about one chunk ended.
public enum TodoModelAnswer: Sendable, Equatable {
    /// The checked to-dos (possibly none).
    case todos([TodoCandidate])
    /// The answer can't be used and asking again would not help: refused, not the JSON asked for, too long, a
    /// language or context the model does not take. The extractive engine pulls this chunk instead, stored as
    /// the model's, so it is not asked again.
    case unusable
    /// The model could not take the chunk now (busy, its assets not ready). The extractive engine pulls it
    /// meanwhile, stored as extractive, so a later run asks the model again.
    case retryLater
}

extension TodoExtraction {
    /// Longest answer read, in bytes.
    public static let maximumAnswer = 16_384

    /// Asks `source` about one chunk and checks its answer by hand.
    public static func ask(_ source: any TodoModelSource, model: ModelRef, chunk: TodoChunk, passages: [TodoPassage],
                           timeZone: TimeZone) async throws -> TodoModelAnswer {
        let request = request(chunk, passages: passages, model: model.model)
        var text = ""
        var reason: StopReason?
        do {
            for try await event in source.stream(request) {
                try Task.checkCancellation()
                guard case .event(let event) = event else { continue }
                switch event {
                case .text(let delta):
                    text += delta
                    guard text.utf8.count <= maximumAnswer else { return .unusable }
                case .finished(let finish):
                    reason = finish
                case .toolCall, .usage:
                    break
                }
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            try Task.checkCancellation()
            return isTransient(error) ? .retryLater : .unusable
        }
        guard reason == .complete,
              let found = candidates(fromReply: text, chunk: chunk, passages: passages, timeZone: timeZone) else { return .unusable }
        return .todos(found)
    }

    /// Whether a request that failed may well succeed on a later run, as conversation cards decide it: the model
    /// busy or rate limited, not ready or its assets unavailable, offline, a server error, a router with no model
    /// now, and any error a provider does not name. A refusal, an unusable answer, a context too long, a language
    /// the model does not take, a request refused before sending, or an answer from off the phone is final.
    public static func isTransient(_ error: any Error) -> Bool {
        if error is TodoModelLeftPhone { return false }
        if error is RoutingError { return true }
        guard let error = error as? ModelError else { return true }
        switch error {
        case .rateLimited, .unavailable, .offline, .server: return true
        case .notConfigured, .unauthorized, .overBudget, .contextTooLong, .invalidResponse, .responseTooLarge, .unsupportedLanguage,
             .blocked: return false
        }
    }
}
