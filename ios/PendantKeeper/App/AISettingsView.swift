import Foundation
import Observation
import PendantAssistant
import PendantModels
import SwiftUI

/// Archive › AI settings (docs/keeper-ai-design.md §2.5). Models and routes come from config and
/// choices are saved under Assistant Library. Phase 1b adds keys, the activity log and spending; with
/// `KEEPER_AI_NETWORK` the Claude, OpenAI-compatible and Mac adapters can run.
@MainActor
@Observable
final class AISettingsModel {
    static let features: [Feature] = [.ask, .suggestions]

    private let services: AIServices?
    private var library: AssistantLibrary? { services?.library }
    private(set) var registry: ModelRegistry?
    private(set) var policies: [Feature: FeaturePolicy] = [:]
    private(set) var settingsState: AssistantLibrary.FileState = .absent
    private(set) var foreground: [Feature: RouteDecision] = [:]
    private(set) var background: [Feature: RouteDecision] = [:]
    private(set) var keyStatus: [String: KeyStatus] = [:]
    private(set) var spending: [String: Double] = [:]
    private(set) var activity: [ActivityEntry] = []
    private(set) var monthRequests = 0
    private(set) var monthCost = 0.0
    private(set) var ledgerProblem: String?
    /// The latest result of "Test key" or "Refresh models", per provider. Never contains the key.
    private(set) var setupResult: [String: String] = [:]
    private(set) var busy: Set<String> = []
    var problem: String?
    /// "Let Shortcuts get transcripts without asking" (phase 2b). Off unless the owner turns it on.
    private(set) var shortcutsWithoutAsking = false
    /// Why the Shortcuts setting could not be read. Until fixed, Shortcuts asks every time.
    private(set) var shortcutsProblem: String?

    init(services: AIServices? = .shared) {
        self.services = services
    }

    var catalog: ModelCatalog? { registry?.catalog }
    var networkEnabled: Bool { AIServices.networkEnabled }

    func reload() async {
        guard let services, let library else {
            problem = "Keeper could not find its support folder."
            return
        }
        do {
            registry = try services.registry()
        } catch {
            problem = "The shipped model list could not be read."
            return
        }
        let settings = library.loadFeatureSettings()
        policies = settings.policies
        settingsState = settings.state
        // Shortcuts are off in this release (`KeeperFeatures.shortcuts`): their setting is not read.
        if KeeperFeatures.shortcuts {
            do {
                shortcutsWithoutAsking = try library.loadShortcutSettings().getTranscriptsWithoutAsking
                shortcutsProblem = nil
            } catch {
                shortcutsWithoutAsking = false
                shortcutsProblem = "The Shortcuts setting could not be read, so Shortcuts asks every time. \(AssistantLibrary.describe(error))"
            }
        } else {
            shortcutsWithoutAsking = false
            shortcutsProblem = nil
        }
        guard let registry else { return }
        // Routes and switches decide which keys background use needs; a config edit can change them.
        do {
            try services.updateKeyAccessibility(registry: registry, policies: policies)
        } catch {
            problem = "Keys could not be updated for background use. \(error)"
        }
        for spec in registry.catalog.providers where spec.requiresCredential {
            keyStatus[spec.id] = spec.keyOrigin.flatMap { try? services.credentials.status(provider: spec.id, origin: $0) } ?? KeyStatus.none
        }
        await services.ledger.retrySave()
        spending = await services.ledger.monthlySpend()
        ledgerProblem = await services.ledger.loadProblem
        activity = Array(await services.activity.entries().reversed())
        let month = await services.activity.summary(monthOf: Date())
        (monthRequests, monthCost) = (month.requests, month.costUSD)
        let state = await services.routingState(catalog: registry.catalog, policies: policies)
        let router = ModelRouter(registry: registry, state: state)
        for feature in Self.features {
            foreground[feature] = await router.decide(RoutingContext(feature: feature))
            background[feature] = await router.decide(RoutingContext(feature: feature, background: true))
        }
    }

    /// Saves a key for the provider's current endpoint: its scheme, host and port. The text field is
    /// cleared by the view whatever happens; the key is never shown again.
    func saveKey(_ text: String, for spec: ProviderSpec) async {
        guard let services, let registry else { return }
        guard let key = APIKey(text) else {
            setupResult[spec.id] = "That does not look like a key: it is empty, too long, or has spaces or unusual characters."
            return
        }
        guard let origin = spec.keyOrigin else { return }
        do {
            try services.credentials.save(key, provider: spec.id, origin: origin,
                                          accessibility: services.keyAccessibility(for: spec, registry: registry, policies: policies))
            setupResult[spec.id] = "Key saved for \(origin)."
        } catch {
            setupResult[spec.id] = "The key was not saved. \(error)"
        }
        await reload()
    }

    func removeKey(for spec: ProviderSpec) async {
        do {
            try services?.credentials.remove(provider: spec.id)
            setupResult[spec.id] = "Key removed."
        } catch {
            setupResult[spec.id] = "The key was not removed. \(error)"
        }
        await reload()
    }

    /// Setup requests started from this screen, so they can be stopped when the app leaves the
    /// foreground. Setup never runs in the background.
    private var setupTasks: [UUID: Task<Void, Never>] = [:]

    /// Runs one setup action from a tap, tracked so `sceneMovedToBackground` can cancel it.
    func startSetup(_ work: @escaping @MainActor (AISettingsModel) async -> Void) {
        let id = UUID()
        setupTasks[id] = Task { [weak self] in
            guard let self else { return }
            await work(self)
            self.setupTasks[id] = nil
        }
    }

    /// Cancels every setup request still running or waiting to retry. The transport also refuses
    /// each attempt once the app is in the background; this stops the waiting as well.
    func sceneMovedToBackground() {
        for task in setupTasks.values { task.cancel() }
        setupTasks.removeAll()
    }

    #if KEEPER_AI_NETWORK
    /// "Test key": lists the provider's models with the saved key. Sends no transcript text.
    func testKey(_ spec: ProviderSpec) async {
        guard let services else { return }
        busy.insert(spec.id)
        defer { busy.remove(spec.id) }
        do {
            let count = try await services.setup.testKey(spec)
            setupResult[spec.id] = "The key works. \(spec.name) lists \(count) models."
        } catch {
            setupResult[spec.id] = "Test failed: \(Self.describe(error))"
        }
        await reload()
    }

    /// "Send test prompt": streams a fixed synthetic prompt from one model, for the owner's manual
    /// check of each provider. The reply is shown on screen only, and only its first
    /// `BoundedText.testReplyLimit` bytes are kept, marked when cut short. The rest of the stream is
    /// still read, so the ledger settles on the usage the provider reports.
    func sendTestPrompt(_ spec: ProviderSpec, model modelID: String) async {
        guard let services else { return }
        busy.insert(spec.id)
        defer { busy.remove(spec.id) }
        var reply = BoundedText(limit: BoundedText.testReplyLimit)
        setupResult[spec.id] = "Sending the test prompt to \(modelID)…"
        do {
            for try await event in services.setup.testPrompt(spec, model: modelID) {
                if case .text(let text) = event, !reply.isTruncated {
                    reply.append(text)
                    setupResult[spec.id] = "\(modelID): \(reply.display)"
                }
            }
            if reply.isEmpty { setupResult[spec.id] = "\(modelID) answered with no text." }
        } catch {
            setupResult[spec.id] = "Test prompt failed: \(Self.describe(error))"
        }
        await reload()
    }

    /// Fetches the live model list of a provider whose config allows it and keeps it under
    /// Assistant Library. A listed model without a configured price is not used off the phone.
    func refreshModels(_ spec: ProviderSpec) async {
        guard let services, let library else { return }
        busy.insert(spec.id)
        defer { busy.remove(spec.id) }
        do {
            let models = try await services.setup.listModels(spec)
            var lists = library.loadDiscoveredModels()
            lists[spec.id] = models
            try library.saveDiscoveredModels(lists)
            setupResult[spec.id] = "\(spec.name) lists \(models.count) models."
        } catch {
            setupResult[spec.id] = "Models not refreshed: \(Self.describe(error))"
        }
        await reload()
    }
    #endif

    static func describe(_ error: Error) -> String {
        switch error {
        case is CancellationError: return "Cancelled."
        case let error as ModelError:
            switch error {
            case .notConfigured: return "This provider is not set up. Check its endpoint and key."
            case .unauthorized: return "The provider did not accept the key."
            case .rateLimited(let after):
                return after.map { "Too many requests. Try again \(ProviderErrors.waitDescription($0))." } ?? "Too many requests. Try again shortly."
            case .overBudget: return "This month's budget for this provider is used up."
            case .offline: return "The endpoint could not be reached."
            case .contextTooLong: return "The model’s context window is too small for this request."
            case .server(let status): return "The provider returned an error (HTTP \(status))."
            case .invalidResponse: return "The provider sent a reply Keeper could not read."
            case .responseTooLarge: return "The reply was too large to hold, so Keeper stopped it."
            case .unavailable(let reason), .unsupportedLanguage(let reason): return reason
            case .blocked(let refusal): return refusal.explanation + "."
            }
        default:
            return "Something went wrong."
        }
    }

    func preferred(for feature: Feature) -> ModelRef? { catalog?.route(for: feature).first }

    func isCustomized(_ feature: Feature) -> Bool {
        guard let catalog else { return false }
        return catalog.route(for: feature) != (catalog.defaultRoutes[feature] ?? [])
    }

    /// The chosen model goes first. The shipped route follows as fallback; the router still
    /// skips any entry farther from the iPhone than the one before it.
    func setPreferred(_ ref: ModelRef, for feature: Feature) async {
        guard let library, let catalog else { return }
        let route = [ref] + (catalog.defaultRoutes[feature] ?? []).filter { $0 != ref }
        do {
            try library.saveRoute(route, for: feature)
            problem = nil
        } catch {
            problem = "The route was not changed. \(AssistantLibrary.describe(error))"
        }
        await reload()
    }

    func resetRoute(for feature: Feature) async {
        do {
            try library?.resetRoute(for: feature)
            problem = nil
        } catch {
            problem = "The route was not reset. \(AssistantLibrary.describe(error))"
        }
        await reload()
    }

    func setPolicy(_ policy: FeaturePolicy, for feature: Feature) async {
        guard let library else { return }
        do {
            try library.savePolicies([feature: policy])
            problem = nil
        } catch {
            problem = "The setting was not saved. \(AssistantLibrary.describe(error))"
        }
        // Reloading gives each key the class its provider needs: after the first unlock only for
        // providers a background-enabled feature routes to, unlocked-only for every other.
        await reload()
    }

    func setShortcutsWithoutAsking(_ value: Bool) async {
        guard let library else { return }
        do {
            try library.setShortcutsGetTranscriptsWithoutAsking(value)
            problem = nil
        } catch {
            problem = "The setting was not saved. \(AssistantLibrary.describe(error))"
        }
        await reload()
    }

    func providerName(_ id: String) -> String { catalog?.provider(id)?.name ?? id }
}

struct AISettingsView: View {
    @State private var model = AISettingsModel()
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        List {
            if let problem = model.problem {
                Section { Label(problem, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange) }
            }
            if let registry = model.registry {
                Section {
                    LabeledContent("Translate") { Destination(name: "Apple Translation", locality: .onDevice) }
                    ForEach(AISettingsModel.features, id: \.self) { feature in
                        NavigationLink {
                            AIFeatureRoutingView(model: model, feature: feature)
                        } label: {
                            LabeledContent(feature.title) { DecisionSummary(model: model, decision: model.foreground[feature]) }
                        }
                    }
                } header: {
                    Text("Features")
                } footer: {
                    Text("Every feature starts on this iPhone. Text leaves it only for a feature you switch to home-network or cloud models, and only to a provider set up below. Translate, Ask and Suggestions arrive in later updates; these choices apply then.")
                }
                Section {
                    ForEach(registry.entries) { entry in
                        NavigationLink {
                            AIProviderView(model: model, entry: entry, budget: registry.catalog.budget(for: entry.spec))
                        } label: {
                            ProviderRow(entry: entry, keyStatus: model.keyStatus[entry.id])
                        }
                    }
                } header: {
                    Text("Providers")
                } footer: {
                    if model.networkEnabled {
                        Text("Keys stay in this iPhone's Keychain, each for the endpoint it was entered for. Keeper contacts only the endpoints listed here.")
                    } else {
                        Text("This build has no networking. It sends nothing off the iPhone.")
                    }
                }
                Section {
                    NavigationLink {
                        AIActivityView(model: model)
                    } label: {
                        LabeledContent("This month", value: "\(model.monthRequests) requests · ≈\(model.monthCost.formatted(.currency(code: "USD")))")
                    }
                    if let problem = model.ledgerProblem {
                        Label(problem, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    }
                } header: {
                    Text("Activity")
                } footer: {
                    Text("Each request off the iPhone is listed with its time, provider, model, tokens and estimated cost. The log holds no text.")
                }
                // Hidden while transcript export is off: no Shortcuts action returns transcripts
                // (`KeeperFeatures.transcriptExport`).
                if KeeperFeatures.transcriptExport {
                Section {
                    Toggle("Let Shortcuts get transcripts without asking", isOn: Binding(
                        get: { model.shortcutsWithoutAsking },
                        set: { value in Task { await model.setShortcutsWithoutAsking(value) } }))
                        .disabled(model.shortcutsProblem != nil)
                    if let problem = model.shortcutsProblem {
                        Label(problem, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    }
                } header: {
                    Text("Shortcuts")
                } footer: {
                    Text("When off, Get Keeper transcripts asks you before it gives a shortcut any text, and says how much. Turn on to let an automation run without asking; the shortcut can then pass transcripts to other apps unattended. Private days and recordings are never included either way.")
                }
                }
                ConfigStatusSection(catalog: registry.catalog, settingsState: model.settingsState)
            } else if model.problem == nil {
                ProgressView()
            }
        }
        .navigationTitle("AI settings")
        .task { await model.reload() }
        .onChange(of: scenePhase) { _, phase in
            if phase == .background { model.sceneMovedToBackground() }
        }
    }
}

private struct AIFeatureRoutingView: View {
    let model: AISettingsModel
    let feature: Feature

    var body: some View {
        let policy = model.policies[feature] ?? .onDeviceOnly
        List {
            if let registry = model.registry {
                Section {
                    Picker("Preferred model", selection: Binding(
                        get: { model.preferred(for: feature) },
                        set: { ref in if let ref { Task { await model.setPreferred(ref, for: feature) } } })) {
                        ForEach(registry.models) { descriptor in
                            Text("\(model.providerName(descriptor.ref.provider)) · \(descriptor.name)").tag(Optional(descriptor.ref))
                        }
                    }
                    if model.isCustomized(feature) {
                        Button("Use the default route") { Task { await model.resetRoute(for: feature) } }
                    }
                } footer: {
                    Text("If the preferred model cannot answer before its first word, the next one in the list does. Fallback only moves toward this iPhone.")
                }
                Section("Fallback order") {
                    if let decision = model.foreground[feature] {
                        ForEach(decision.route, id: \.self) { ref in
                            RouteRow(model: model, ref: ref, decision: decision)
                        }
                    }
                }
                Section {
                    LabeledContent("Now") { DecisionSummary(model: model, decision: model.foreground[feature]) }
                    LabeledContent("In the background") { DecisionSummary(model: model, decision: model.background[feature]) }
                } header: {
                    Text("Answers from")
                }
                Section {
                    Toggle("Use models on my home network", isOn: binding(policy, \.allowHomeNetwork))
                    Toggle("Use cloud models", isOn: binding(policy, \.allowCloud))
                    Toggle("Allow off-iPhone use in the background", isOn: binding(policy, \.allowOffDeviceInBackground))
                        .disabled(!policy.allowHomeNetwork && !policy.allowCloud)
                } header: {
                    Text("Where text may go")
                } footer: {
                    Text("Days and recordings marked Private never leave this iPhone. Background use keeps saved keys readable after the first unlock, not only while the iPhone is unlocked.")
                }
            }
        }
        .navigationTitle(feature.title)
    }

    private func binding(_ policy: FeaturePolicy, _ key: WritableKeyPath<FeaturePolicy, Bool>) -> Binding<Bool> {
        Binding(get: { policy[keyPath: key] }, set: { value in
            var next = policy
            next[keyPath: key] = value
            if !next.allowHomeNetwork && !next.allowCloud { next.allowOffDeviceInBackground = false }
            Task { await model.setPolicy(next, for: feature) }
        })
    }
}

private struct AIProviderView: View {
    let model: AISettingsModel
    @Environment(\.scenePhase) private var scenePhase
    let entry: ModelRegistry.Entry
    let budget: Double?
    @State private var keyText = ""
    @State private var testModel: String?

    var body: some View {
        List {
            Section {
                LabeledContent("Runs") { Destination(name: nil, locality: entry.spec.locality) }
                if let host = entry.spec.host { LabeledContent("Endpoint", value: host) }
                LabeledContent("Format", value: entry.spec.kind)
                LabeledContent("Status", value: entry.hasAdapter ? "Supported" : (model.networkEnabled ? "Not supported" : "Not in this build"))
                if entry.spec.locality.leavesPhone {
                    let spent = (model.spending[entry.id] ?? 0).formatted(.currency(code: "USD"))
                    if let budget {
                        LabeledContent("This month", value: "≈\(spent) of \(budget.formatted(.currency(code: "USD")))")
                    } else {
                        LabeledContent("This month", value: "≈\(spent), no budget")
                    }
                }
            }
            if entry.spec.requiresCredential, model.networkEnabled {
                keySection
            }
            #if KEEPER_AI_NETWORK
            if entry.hasAdapter, entry.spec.discoverModels {
                Section {
                    Button("Refresh models") { model.startSetup { await $0.refreshModels(entry.spec) } }
                        .disabled(model.busy.contains(entry.id))
                } footer: {
                    Text("Asks \(entry.spec.host ?? "the endpoint") for its model list. Models it lists without a price set in the model list are not used.")
                }
            }
            if entry.hasAdapter, !entry.spec.models.isEmpty {
                Section {
                    Picker("Model", selection: Binding(get: { testModel ?? entry.spec.models[0].id }, set: { testModel = $0 })) {
                        ForEach(entry.spec.models) { Text($0.name).tag($0.id) }
                    }
                    Button("Send test prompt") {
                        let chosen = testModel ?? entry.spec.models[0].id
                        model.startSetup { await $0.sendTestPrompt(entry.spec, model: chosen) }
                    }
                    .disabled(model.busy.contains(entry.id))
                } footer: {
                    Text("Sends one fixed sentence, \"\(AIServices.testPromptText)\", and shows the reply. No transcript text is sent. It counts against the budget.")
                }
            }
            #endif
            if let result = model.setupResult[entry.id] {
                Section { Text(result).font(.footnote) }
            }
            Section("Models") {
                if entry.spec.models.isEmpty { Text("None listed yet").foregroundStyle(.secondary) }
                ForEach(entry.spec.models) { spec in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(spec.name)
                        Text(details(spec)).font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
        }
        .navigationTitle(entry.spec.name)
        .onChange(of: scenePhase) { _, phase in
            if phase == .background { model.sceneMovedToBackground() }
        }
    }

    @ViewBuilder private var keySection: some View {
        let status = model.keyStatus[entry.id] ?? KeyStatus.none
        Section {
            switch status {
            case .none:
                LabeledContent("Key", value: "None saved")
            case .saved(let accessibility):
                LabeledContent("Key", value: accessibility == .afterFirstUnlockThisDeviceOnly ? "Saved · readable after first unlock" : "Saved · readable while unlocked")
            case .savedForOtherOrigin:
                Label("The saved key was entered for another endpoint, port or scheme and is never sent here. Enter it again.", systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
            case .mustBeEnteredAgain:
                Label("Enter this key again. An earlier version saved it in a format that does not say exactly which address it was for, so it is never sent.", systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
            }
            SecureField(status == KeyStatus.none ? "Paste key" : "Paste a new key", text: $keyText)
                .textContentType(.password)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
            Button("Save key") {
                let text = keyText
                keyText = ""
                Task { await model.saveKey(text, for: entry.spec) }
            }
            .disabled(keyText.isEmpty || entry.spec.keyOrigin == nil)
            #if KEEPER_AI_NETWORK
            if case .saved = status {
                Button("Test key") { model.startSetup { await $0.testKey(entry.spec) } }
                    .disabled(model.busy.contains(entry.id))
            }
            #endif
            if status != KeyStatus.none {
                Button("Remove key", role: .destructive) { Task { await model.removeKey(for: entry.spec) } }
            }
        } header: {
            Text("API key")
        } footer: {
            Text("Kept in this iPhone's Keychain for \(entry.spec.host ?? "this endpoint") only, never synced, and never written to files, logs or exports. Test key asks for the model list and sends no transcript text.")
        }
    }

    private func details(_ spec: ModelSpec) -> String {
        var parts = [spec.id, "\(spec.capabilities.contextTokens.formatted()) tokens"]
        if spec.capabilities.json != .none { parts.append("JSON") }
        if let price = spec.price {
            if price.isFree {
                parts.append("Free")
            } else {
                parts.append("≈$\(price.input.formatted()) in / $\(price.output.formatted()) out per million")
                if let top = price.tiers?.last {
                    parts.append("$\(top.input.formatted()) / $\(top.output.formatted()) above \(top.aboveInputTokens.formatted()) input tokens")
                }
            }
        } else if entry.spec.locality.leavesPhone {
            parts.append("No price set, not used under the budget")
        }
        return parts.joined(separator: " · ")
    }
}

private struct ProviderRow: View {
    let entry: ModelRegistry.Entry
    let keyStatus: KeyStatus?

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(entry.spec.name)
            HStack(spacing: 6) {
                Destination(name: nil, locality: entry.spec.locality)
                Text("· \(entry.spec.models.count) models")
                if !entry.hasAdapter { Text("· not in this build") }
                if entry.hasAdapter, entry.spec.requiresCredential {
                    switch keyStatus ?? KeyStatus.none {
                    case .saved: Text("· key saved")
                    case .none: Text("· no key")
                    case .savedForOtherOrigin: Text("· key for another endpoint")
                    case .mustBeEnteredAgain: Text("· enter this key again")
                    }
                }
            }
            .font(.caption).foregroundStyle(.secondary)
        }
    }
}

private struct RouteRow: View {
    let model: AISettingsModel
    let ref: ModelRef
    let decision: RouteDecision

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text("\(model.providerName(ref.provider)) · \(ref.model)")
                Spacer()
                if decision.selected?.ref == ref {
                    Text("Answers").font(.caption.bold()).foregroundStyle(.green)
                }
            }
            if let locality = model.catalog?.provider(ref.provider)?.locality {
                Destination(name: nil, locality: locality).font(.caption)
            }
            if let skip = decision.skipped.first(where: { $0.ref == ref }) {
                Text(skip.reason.explanation).font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}

/// The activity log: one row per request off the iPhone, with no text (§4.2).
private struct AIActivityView: View {
    let model: AISettingsModel

    var body: some View {
        List {
            if model.activity.isEmpty {
                Text("No requests yet").foregroundStyle(.secondary)
            }
            ForEach(model.activity) { entry in
                VStack(alignment: .leading, spacing: 2) {
                    HStack {
                        Text("\(model.providerName(entry.provider)) · \(entry.model ?? (entry.purpose == .setup ? "model list" : "—"))")
                        Spacer()
                        Text(entry.time.formatted(date: .abbreviated, time: .shortened)).font(.caption).foregroundStyle(.secondary)
                    }
                    Text(details(entry)).font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .navigationTitle("Activity")
    }

    private func details(_ entry: ActivityEntry) -> String {
        var parts = [entry.purpose == .setup ? "Setup" : Feature(entry.feature).title]
        if let host = entry.host { parts.append(host) }
        if entry.background { parts.append("background") }
        if entry.attempt > 1 { parts.append("retry \(entry.attempt - 1)") }
        if entry.passageCount > 0 { parts.append("\(entry.passageCount) passages") }
        if entry.inputTokens != nil || entry.outputTokens != nil {
            parts.append("\(entry.inputTokens ?? 0) in / \(entry.outputTokens ?? 0) out tokens")
        }
        if let cost = entry.costUSD, cost > 0 {
            parts.append("\(entry.costIsWorstCase ? "≤" : "≈")\(cost.formatted(.currency(code: "USD")))")
        }
        parts.append(outcome(entry.outcome))
        return parts.joined(separator: " · ")
    }

    private func outcome(_ outcome: ActivityEntry.Outcome) -> String {
        switch outcome {
        case .completed(.complete): "Done"
        case .completed(.length): "Stopped at the length limit"
        case .completed(.toolUse): "Done"
        case .completed(.refused): "The model declined"
        case .cancelled: "Cancelled"
        case .failed(let kind, let status): status.map { "Failed (\(kind.rawValue), HTTP \($0))" } ?? "Failed (\(kind.rawValue))"
        case .blocked(let refusal): "Not sent: \(refusal.explanation)"
        case .overBudget: "Not sent: over budget"
        }
    }
}

private struct DecisionSummary: View {
    let model: AISettingsModel
    let decision: RouteDecision?

    var body: some View {
        if let selected = decision?.selected {
            VStack(alignment: .trailing, spacing: 2) {
                Text("\(selected.provider.name) · \(selected.model.id)")
                Destination(name: nil, locality: selected.locality).font(.caption)
            }
        } else if let decision {
            VStack(alignment: .trailing, spacing: 2) {
                Text("No model available")
                if let last = decision.skipped.last { Text(last.reason.explanation).font(.caption) }
            }
            .foregroundStyle(.secondary)
        } else {
            ProgressView()
        }
    }
}

/// The destination chip: where text goes when this model runs.
private struct Destination: View {
    let name: String?
    let locality: Locality

    var body: some View {
        let label = switch locality {
        case .onDevice: "On this iPhone"
        case .homeNetwork: "Home network · leaves iPhone"
        case .cloud: "Cloud · leaves iPhone"
        }
        let icon = switch locality {
        case .onDevice: "iphone"
        case .homeNetwork: "house"
        case .cloud: "cloud"
        }
        Label(name.map { "\($0) · \(label)" } ?? label, systemImage: icon)
    }
}

private struct ConfigStatusSection: View {
    let catalog: ModelCatalog
    let settingsState: AssistantLibrary.FileState

    var body: some View {
        Section {
            switch catalog.userLayer {
            case .absent:
                LabeledContent("Model list", value: "Shipped defaults")
            case .applied:
                LabeledContent("Model list", value: "Defaults + your file")
            case .rejected(let issues):
                Label("Your providers.user.json was not used. Keeper is using the shipped defaults and will not change the file until it is fixed or removed.",
                      systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                ForEach(Array(issues.enumerated()), id: \.offset) { _, issue in
                    Text(issue.message).font(.footnote)
                }
            }
            if case .rejected(let issues) = settingsState {
                Label("Your feature-settings.json was not used, so every feature stays on this iPhone. Keeper will not change it until it is fixed or removed.",
                      systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                ForEach(Array(issues.enumerated()), id: \.offset) { _, issue in
                    Text(issue.message).font(.footnote)
                }
            }
            ForEach(Array(catalog.warnings.enumerated()), id: \.offset) { _, warning in
                Text(warning.message).font(.footnote).foregroundStyle(.secondary)
            }
        } header: {
            Text("Configuration")
        } footer: {
            Text("Add endpoints, models and prices in Assistant Library/providers.user.json. It holds no keys; enter them on each provider's page.")
        }
    }
}

extension Feature {
    var title: String {
        switch self {
        case .ask: "Ask"
        case .suggestions: "Suggestions"
        case .translate: "Translate"
        default: rawValue.capitalized
        }
    }
}
