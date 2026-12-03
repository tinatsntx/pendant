import Foundation
import PendantModels

/// One step of a scripted reply.
public enum ScriptStep: Sendable, Equatable {
    case event(ModelEvent)
    /// Waits, honouring cancellation.
    case pause(milliseconds: Int)
    /// Throws before or after output, depending on where it appears.
    case fail(ModelError)
    /// Waits until the consumer cancels.
    case hang

    public static func text(_ text: String) -> ScriptStep { .event(.text(text)) }
    public static let finish = ScriptStep.event(.finished(.complete))
}

/// What a scripted provider saw. Shared across the provider's copies and safe to read from tests.
public final class ScriptProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var _requests: [ModelRequest] = []
    private var _cancellations = 0
    private var _completions = 0

    public init() {}

    public var requests: [ModelRequest] { locked { _requests } }
    /// Streams that ended because the consumer went away or cancelled.
    public var cancellations: Int { locked { _cancellations } }
    /// Streams that ran their script to the end.
    public var completions: Int { locked { _completions } }

    func record(_ request: ModelRequest) { locked { _requests.append(request) } }
    func recordCancellation() { locked { _cancellations += 1 } }
    func recordCompletion() { locked { _completions += 1 } }

    private func locked<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }
}

/// A `ModelProvider` that replays a script. It drives every feature test: streams, tool calls,
/// refusals, errors and cancellation. It sends nothing anywhere.
public struct ScriptedModelProvider: ModelProvider {
    public let descriptor: ProviderDescriptor
    public let modelList: [ModelDescriptor]
    public let script: [ScriptStep]
    public let available: ProviderAvailability
    public let probe: ScriptProbe

    public init(descriptor: ProviderDescriptor, models: [ModelDescriptor], script: [ScriptStep],
                available: ProviderAvailability = .available, probe: ScriptProbe = ScriptProbe()) {
        self.descriptor = descriptor
        self.modelList = models
        self.script = script
        self.available = available
        self.probe = probe
    }

    /// A standalone fake with one model, `fake/scripted`.
    public init(script: [ScriptStep], locality: Locality = .onDevice, probe: ScriptProbe = ScriptProbe()) {
        let capabilities = ModelCapabilities(json: .schema, contextTokens: 8_192, maxOutputTokens: 1_024)
        self.init(descriptor: ProviderDescriptor(id: "fake", name: "Scripted", kind: "scripted", locality: locality, host: nil),
                  models: [ModelDescriptor(ref: ModelRef(provider: "fake", model: "scripted"), name: "Scripted",
                                           capabilities: capabilities)],
                  script: script, probe: probe)
    }

    /// Adapter for a config entry, for registry and router tests.
    public init(spec: ProviderSpec, script: [ScriptStep], available: ProviderAvailability = .available,
                probe: ScriptProbe = ScriptProbe()) {
        self.init(descriptor: spec.descriptor, models: spec.models.map { $0.descriptor(provider: spec.id) },
                  script: script, available: available, probe: probe)
    }

    public func models() async throws -> [ModelDescriptor] { modelList }

    public func availability() async -> ProviderAvailability { available }

    public func send(_ request: ModelRequest) -> AsyncThrowingStream<ModelEvent, Error> {
        probe.record(request)
        let script = script, probe = probe
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    for step in script {
                        try Task.checkCancellation()
                        switch step {
                        case .event(let event): continuation.yield(event)
                        case .pause(let milliseconds): try await Task.sleep(nanoseconds: UInt64(milliseconds) * 1_000_000)
                        case .fail(let error): throw error
                        case .hang:
                            while true { try await Task.sleep(nanoseconds: 1_000_000_000) }
                        }
                    }
                    probe.recordCompletion()
                    continuation.finish()
                } catch is CancellationError {
                    continuation.finish(throwing: CancellationError())
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { termination in
                if case .cancelled = termination { probe.recordCancellation() }
                task.cancel()
            }
        }
    }
}
