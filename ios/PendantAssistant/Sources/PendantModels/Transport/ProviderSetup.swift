#if !KEEPER_AI_NETWORK_DISABLED
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import PendantModels

/// Listing a provider's models and testing its key, from AI settings (§3.2, §4.4).
///
/// Both call the provider's model list. They send the key and no transcript text, run only from a
/// tap in the foreground, pass the outbound gate and appear in the activity log.
public struct ProviderSetup: Sendable {
    let environment: TransportEnvironment

    public init(environment: TransportEnvironment) {
        self.environment = environment
    }

    /// The provider's live model list, for providers whose config allows discovery or to test a key.
    /// Prices never come from a live list, so a discovered model without a configured price is not used.
    public func listModels(_ spec: ProviderSpec, background: Bool = false) async throws -> [ModelEntry] {
        let transport = ProviderTransport(spec: spec, environment: environment)
        let wire: WireRequest = switch spec.kind {
        case ProviderKind.anthropicMessages: AnthropicMessagesWire.modelsRequest(headers: spec.headers)
        case ProviderKind.openAIChatCompletions: OpenAIChatWire.modelsRequest(headers: spec.headers)
        default: throw ModelError.notConfigured
        }
        var log = transport.entry(model: nil, feature: "setup", purpose: .setup, background: background, passageCount: 0)
        var status: Int?
        // The scene state the request was decided on, sent or refused, for the activity log.
        var foreground = true
        do {
            let response: HTTPStreamResponse
            do {
                response = try await transport.open(wire, purpose: .setup(background: background), observedForeground: &foreground)
            } catch {
                log.background = background || !foreground
                throw error
            }
            log.background = background || !foreground
            defer { response.cancel() }
            status = response.status
            let body = await response.collect(limit: 4 << 20)
            guard (200..<300).contains(response.status) else {
                throw ProviderErrors.error(status: response.status,
                                           retryAfter: ProviderErrors.retryAfter(response.header("retry-after"), now: environment.now()),
                                           body: body)
            }
            let models = try ModelListParser.parse(body)
            await transport.record(log, outcome: .completed(.complete))
            return models
        } catch {
            let mapped = HTTPStream.map(error)
            let outcome: ActivityEntry.Outcome = switch mapped {
            case is CancellationError: .cancelled
            case ModelError.blocked(let refusal): .blocked(refusal)
            default: .failed(AILog.ErrorKind(mapped), httpStatus: status)
            }
            await transport.record(log, outcome: outcome)
            throw mapped
        }
    }

    /// "Test key": the model list with the saved key. Returns how many models it lists.
    public func testKey(_ spec: ProviderSpec) async throws -> Int {
        try await listModels(spec).count
    }

    /// The fixed prompt "Send test prompt" streams, for the owner's manual check of each provider.
    /// It is synthetic and holds no transcript text.
    public static let testPromptText = "This is a connection test from Pendant Keeper. Reply with one short sentence."

    /// Streams the fixed test prompt from one model, from a tap in AI settings. It passes the gate as
    /// setup, reserves its worst-case cost under the budget like any request, and is logged as setup.
    /// Like every setup request, each attempt and retry first checks that the app is still in the
    /// foreground (`TransportEnvironment.inForeground`), so none starts after it moves away.
    /// The model's reply is returned for the screen; it is never logged.
    public func testPrompt(_ spec: ProviderSpec, model: String, maxOutputTokens: Int = 64) -> AsyncThrowingStream<ModelEvent, Error> {
        let wire: NetworkModelProvider.Wire
        switch spec.kind {
        case ProviderKind.anthropicMessages: wire = .anthropicMessages
        case ProviderKind.openAIChatCompletions: wire = .openAIChatCompletions
        default: return AsyncThrowingStream { $0.finish(throwing: ModelError.notConfigured) }
        }
        let request = ModelRequest(model: model, messages: [.user(Self.testPromptText)], maxOutputTokens: maxOutputTokens,
                                   feature: Feature("setup"), sources: .ownerTextOnly)
        return NetworkModelProvider(spec: spec, wire: wire, environment: environment).send(request, setup: true)
    }
}
#endif
