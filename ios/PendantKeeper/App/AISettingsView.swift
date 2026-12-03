import Foundation
import Observation
import PendantModels
import SwiftUI

/// Archive › AI settings (docs/keeper-ai-design.md §2.5). Phase 1a: models and routes come from config,
/// choices are saved under Assistant Library, and only Apple's on-device model can run.
@MainActor
@Observable
final class AISettingsModel {
    static let features: [Feature] = [.ask, .suggestions]

    private let library: AssistantLibrary?
    private(set) var registry: ModelRegistry?
    private(set) var policies: [Feature: FeaturePolicy] = [:]
    private(set) var settingsState: AssistantLibrary.FileState = .absent
    private(set) var foreground: [Feature: RouteDecision] = [:]
    private(set) var background: [Feature: RouteDecision] = [:]
    var problem: String?

    init() {
        library = (try? SyncJournalStore.defaultDirectory()).map { AssistantLibrary(support: $0) }
    }

    var catalog: ModelCatalog? { registry?.catalog }

    func reload() async {
        guard let library else {
            problem = "Keeper could not find its support folder."
            return
        }
        do {
            registry = ModelRegistry(catalog: try library.loadCatalog())
        } catch {
            problem = "The shipped model list could not be read."
            return
        }
        let settings = library.loadFeatureSettings()
        policies = settings.policies
        settingsState = settings.state
        guard let registry else { return }
        let router = ModelRouter(registry: registry, state: RoutingState(policies: policies))
        for feature in Self.features {
            foreground[feature] = await router.decide(RoutingContext(feature: feature))
            background[feature] = await router.decide(RoutingContext(feature: feature, background: true))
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
        await reload()
    }

    func providerName(_ id: String) -> String { catalog?.provider(id)?.name ?? id }
}

struct AISettingsView: View {
    @State private var model = AISettingsModel()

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
                    Text("Every feature starts on this iPhone. Translate, Ask and Suggestions arrive in later updates; these choices apply then.")
                }
                Section {
                    ForEach(registry.entries) { entry in
                        NavigationLink {
                            AIProviderView(entry: entry, budget: registry.catalog.budget(for: entry.spec))
                        } label: {
                            ProviderRow(entry: entry)
                        }
                    }
                } header: {
                    Text("Providers")
                } footer: {
                    Text("Keys for Claude and OpenAI are entered in a later update. This version sends nothing off the iPhone.")
                }
                ConfigStatusSection(catalog: registry.catalog, settingsState: model.settingsState)
            } else if model.problem == nil {
                ProgressView()
            }
        }
        .navigationTitle("AI settings")
        .task { await model.reload() }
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
                    Text("Days and recordings marked Private never leave this iPhone.")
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
    let entry: ModelRegistry.Entry
    let budget: Double?

    var body: some View {
        List {
            Section {
                LabeledContent("Runs") { Destination(name: nil, locality: entry.spec.locality) }
                if let host = entry.spec.host { LabeledContent("Endpoint", value: host) }
                LabeledContent("Format", value: entry.spec.kind)
                LabeledContent("Status", value: entry.hasAdapter ? "Supported" : "Later update")
                if entry.spec.requiresCredential { LabeledContent("Key", value: "Entered in a later update") }
                if entry.spec.locality.leavesPhone, let budget {
                    LabeledContent("Monthly budget", value: budget.formatted(.currency(code: "USD")))
                }
                if entry.spec.discoverModels { Text("Lists its own models once it can be reached.").font(.footnote) }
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

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(entry.spec.name)
            HStack(spacing: 6) {
                Destination(name: nil, locality: entry.spec.locality)
                Text("· \(entry.spec.models.count) models")
                if !entry.hasAdapter { Text("· later update") }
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
            Text("Add endpoints and models in Assistant Library/providers.user.json. It holds no keys.")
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
