import Foundation
#if canImport(FoundationModels)
import FoundationModels
#endif

/// Apple's on-device model through FoundationModels (iOS 26 and later). Text never leaves the phone.
///
/// JSON output is requested in the instructions, and the reply must be a JSON object. That is all
/// this version enforces, so the config can advertise `json: object` and no more (a schema claim is
/// lowered with a warning). Guided generation from a JSON schema (`DynamicGenerationSchema`), which
/// would enforce the schema, is left for the suggestions phase (4a).
public struct AppleOnDeviceProvider: ModelProvider {
    public let spec: ProviderSpec

    public init(spec: ProviderSpec) {
        self.spec = spec
    }

    public var descriptor: ProviderDescriptor {
        ProviderDescriptor(id: spec.id, name: spec.name, kind: spec.kind, locality: .onDevice, host: nil)
    }

    public func models() async throws -> [ModelDescriptor] {
        spec.models.map { $0.descriptor(provider: spec.id) }
    }

    public func availability() async -> ProviderAvailability {
        Self.systemAvailability()
    }

    public static func systemAvailability() -> ProviderAvailability {
        #if canImport(FoundationModels)
        if #available(iOS 26, macOS 26, *) {
            switch SystemLanguageModel.default.availability {
            case .available: return .available
            case .unavailable(.deviceNotEligible): return .unavailable("This device does not support Apple Intelligence")
            case .unavailable(.appleIntelligenceNotEnabled): return .unavailable("Apple Intelligence is off")
            case .unavailable(.modelNotReady): return .unavailable("Apple's model is still downloading")
            case .unavailable: return .unavailable("Apple's model is unavailable")
            }
        }
        return .unavailable("Needs iOS 26 or later")
        #else
        return .unavailable("Apple's on-device model is not available on this platform")
        #endif
    }

    public func send(_ request: ModelRequest) -> AsyncThrowingStream<ModelEvent, Error> {
        AsyncThrowingStream { continuation in
            guard request.tools.isEmpty else {
                continuation.finish(throwing: ModelError.unavailable("Apple's on-device model is given no tools"))
                return
            }
            guard request.messages.last?.role == .user else {
                continuation.finish(throwing: ModelError.invalidResponse)
                return
            }
            #if canImport(FoundationModels)
            if #available(iOS 26, macOS 26, *) {
                let task = Task {
                    do {
                        try await Self.generate(request, into: continuation)
                        continuation.finish()
                    } catch {
                        continuation.finish(throwing: Task.isCancelled ? CancellationError() : Self.mapped(error))
                    }
                }
                continuation.onTermination = { _ in task.cancel() }
                return
            }
            #endif
            continuation.finish(throwing: ModelError.unavailable("Needs iOS 26 or later"))
        }
    }

    /// The session's instructions: the system text, plus the JSON rule when JSON is requested.
    static func instructions(for request: ModelRequest) -> String? {
        var parts: [String] = []
        if let system = request.system, !system.isEmpty { parts.append(system) }
        if case .json(let schema) = request.output {
            var rule = "Reply with one JSON object only, with no prose and no code fence."
            if let schema { rule += " It must match this JSON schema: \(schema.jsonText)" }
            parts.append(rule)
        }
        return parts.isEmpty ? nil : parts.joined(separator: "\n\n")
    }

    /// FoundationModels takes one prompt per turn. Earlier turns are quoted ahead of the current one.
    static func prompt(for messages: [ModelMessage]) -> String {
        guard let current = messages.last else { return "" }
        let earlier = messages.dropLast()
        guard !earlier.isEmpty else { return current.text }
        let history = earlier.map { "\($0.role == .user ? "User" : "Assistant"): \($0.text)" }.joined(separator: "\n")
        return "Earlier conversation:\n\(history)\n\nCurrent message:\n\(current.text)"
    }

    /// Strips a code fence some models add, then requires a JSON object. A schema in the request is
    /// passed in the instructions but not checked here.
    static func validatedJSON(_ text: String) throws -> String {
        var body = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if body.hasPrefix("```"), body.hasSuffix("```"), let newline = body.firstIndex(of: "\n") {
            body = String(body[body.index(after: newline)..<body.index(body.endIndex, offsetBy: -3)])
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        // The same strict parser as the settings files: no trailing commas, no repeated keys.
        guard AssistantLibrary.strictProblem(Data(body.utf8)) == nil else { throw ModelError.invalidResponse }
        return body
    }

    /// The text a cumulative snapshot adds after what was already sent, or nil when it adds nothing or does
    /// not extend it. Compared by Unicode scalar, not by character: a snapshot can extend the last character
    /// (a combining mark or an emoji joiner) without adding a new one, and a character-level prefix check
    /// would drop or repeat that text. Appending the returned scalars rebuilds the snapshot exactly.
    static func streamDelta(emitted: String, snapshot: String) -> String? {
        let sent = emitted.unicodeScalars, now = snapshot.unicodeScalars
        guard now.count > sent.count, now.starts(with: sent) else { return nil }
        var delta = String.UnicodeScalarView()
        delta.append(contentsOf: now.dropFirst(sent.count))
        return String(delta)
    }

    static func mapped(_ error: Error) -> Error {
        if error is ModelError || error is CancellationError { return error }
        #if canImport(FoundationModels)
        if #available(iOS 26, macOS 26, *), let generation = error as? LanguageModelSession.GenerationError {
            switch generation {
            case .exceededContextWindowSize: return ModelError.contextTooLong
            case .rateLimited, .concurrentRequests: return ModelError.rateLimited(retryAfter: nil)
            case .assetsUnavailable: return ModelError.unavailable("Apple's model is still downloading")
            case .unsupportedLanguageOrLocale: return ModelError.unsupportedLanguage("Apple's model does not support this language")
            default: return ModelError.invalidResponse
            }
        }
        #endif
        return ModelError.invalidResponse
    }

    #if canImport(FoundationModels)
    @available(iOS 26, macOS 26, *)
    private static func generate(_ request: ModelRequest,
                                 into continuation: AsyncThrowingStream<ModelEvent, Error>.Continuation) async throws {
        let session = LanguageModelSession(instructions: instructions(for: request))
        let options = GenerationOptions(temperature: request.parameters["temperature"]?.doubleValue,
                                        maximumResponseTokens: request.maxOutputTokens)
        let prompt = prompt(for: request.messages)
        do {
            if case .json = request.output {
                let response = try await session.respond(to: prompt, options: options)
                try Task.checkCancellation()
                continuation.yield(.text(try validatedJSON(response.content)))
            } else {
                var emitted = ""
                for try await snapshot in session.streamResponse(to: prompt, options: options) {
                    try Task.checkCancellation()
                    let text = snapshot.content
                    // Snapshots are cumulative. Send only what is new.
                    guard let delta = Self.streamDelta(emitted: emitted, snapshot: text) else { continue }
                    continuation.yield(.text(delta))
                    emitted = text
                }
            }
            try Task.checkCancellation()
            continuation.yield(.finished(.complete))
        } catch let error as LanguageModelSession.GenerationError {
            switch error {
            case .guardrailViolation, .refusal: continuation.yield(.finished(.refused))
            default: throw error
            }
        }
    }
    #endif
}
