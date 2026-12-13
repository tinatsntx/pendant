import Foundation

/// Why a request was stopped before anything left the phone. No case carries text.
public enum OutboundRefusal: String, Sendable, Codable, Equatable, CaseIterable {
    /// The address is not the provider's configured endpoint. Only hosts in the config can be contacted (§4.1).
    case hostNotInConfig
    /// Plain http to a host that is not on the home network. Cloud requests use https only (§4.4).
    case insecureScheme
    /// The feature's switch for this provider's locality is off (§4.3).
    case featureNotAllowed
    /// A background request without the feature's "Allow cloud in background" switch (§4.3).
    case backgroundNotAllowed
    /// The text comes from a Private recording or day, or its sources are unknown (§4.3).
    case privateMaterial
    /// Listing models and testing a key are done only from the AI settings screen, in the foreground.
    case setupNotForeground
    /// An off-phone model with no price. Unknown prices count as paid and cannot be counted (§4.6).
    case priceUnknown
    /// The provider's key was saved for a different origin (scheme, host or port) (§4.4).
    case keyNotForHost
    /// The usage ledger could not save the reservation, so a paid request cannot be counted (§4.6).
    case ledgerNotSaved
    /// The switches, the model list or the Private marks changed after the gate read them and before
    /// the request started, so the decision may rest on a permission that no longer holds. Nothing
    /// was sent, and the request is not retried.
    case policyChanged

    public var explanation: String {
        switch self {
        case .hostNotInConfig: "Only the endpoint in the model list can be contacted"
        case .insecureScheme: "Cloud providers must use https"
        case .featureNotAllowed: "Off-iPhone use is off for this feature"
        case .backgroundNotAllowed: "Off-iPhone use in the background is off"
        case .privateMaterial: "Private recordings stay on this iPhone"
        case .setupNotForeground: "Model lists and key tests run only from AI settings"
        case .priceUnknown: "No price set, so its spending cannot be counted against a budget"
        case .keyNotForHost: "The key was saved for a different address, port or scheme. Enter it again."
        case .ledgerNotSaved: "Spending could not be saved, so paid models are paused"
        case .policyChanged: "AI settings changed while the request was starting. Try again."
        }
    }
}

/// The Private marks on days and recordings, read at the moment a request is assembled (§4.3).
///
/// Phase 2b stores the marks and adds the shared source check that every off-phone path calls.
/// The outbound gate reads them again for every network request as a last check.
public protocol PrivacyMarks: Sendable {
    /// The recordings among `ids` that are Private now, either themselves or through their day.
    func privateRecordings(among ids: Set<String>) async -> Set<String>
    /// The same check on sources read in the same step as the text being judged, never looked up again
    /// by ID. Marks that do not read transcript sources answer as `privateRecordings(among:)`.
    func privateRecordings(among ids: Set<String>, snapshots: [String: TranscriptSource]) async -> Set<String>
    /// Whether the answer depends on the archive's page clock now, as when a day is marked, so a change
    /// to the archive can change it. Default false.
    func dependsOnArchive() async -> Bool
    /// Why the marks cannot judge recordings now, such as an archive Keeper is still checking; nil when
    /// they can. Meanwhile `privateRecordings` counts every recording it cannot judge as Private, so
    /// callers that show a message refuse with this one instead of "everything is Private".
    func unavailable() async -> String?
    /// Every absolute stretch of time a Private day mark covers now, held marks included (phase 6a-4). On-device Ask
    /// leaves out imported Limitless history that overlaps any of them. Nil when the marks can't say (unreadable, a
    /// mark whose stretch can't be read, or marks that don't know days), which callers treat as covering everything.
    /// Default nil: marks that don't implement it never vouch for imported history.
    func privateDayStretches() async -> [DateInterval]?
}

extension PrivacyMarks {
    public func unavailable() async -> String? { nil }
    public func privateDayStretches() async -> [DateInterval]? { nil }
    public func privateRecordings(among ids: Set<String>, snapshots: [String: TranscriptSource]) async -> Set<String> {
        await privateRecordings(among: ids)
    }
    public func dependsOnArchive() async -> Bool { false }
}

/// Treats every recording as Private. Keeper uses this until phase 2b stores real marks, so no
/// recording text can leave the phone before the shared source check exists. No 1b feature sends
/// recording text, so nothing that works today is blocked by it.
public struct EveryRecordingPrivate: PrivacyMarks {
    public init() {}
    public func privateRecordings(among ids: Set<String>) async -> Set<String> { ids }
}

/// A fixed set of Private recordings, for tests and previews.
public struct FixedPrivacyMarks: PrivacyMarks {
    public var privateIDs: Set<String>
    public init(privateIDs: Set<String>) { self.privateIDs = privateIDs }
    public func privateRecordings(among ids: Set<String>) async -> Set<String> { ids.intersection(privateIDs) }
}

/// Decides, for each network request, whether it may leave the phone (§4.1, §4.3).
///
/// The transport calls it before every request it sends, including each retry, so no feature
/// can skip it. It reads the feature switches and Private marks as they stand at that moment.
public struct OutboundGate: Sendable {
    public enum Purpose: Sendable, Equatable {
        /// A model request for a feature.
        case feature(Feature, background: Bool, sources: TextSources)
        /// Listing models or testing a key. It carries no recording text and runs only from a tap
        /// in AI settings.
        case setup(background: Bool)

        /// The same request made while the app is in the background.
        public var inBackground: Purpose {
            switch self {
            case .setup: .setup(background: true)
            case .feature(let feature, _, let sources): .feature(feature, background: true, sources: sources)
            }
        }

        public var isBackground: Bool {
            switch self {
            case .setup(let background), .feature(_, let background, _): background
            }
        }
    }

    /// The gate's answer for one request in each scene state, both derived from one snapshot of the
    /// switches and Private marks, taken when `verdicts` reads them. A transport takes them before it
    /// issues a request, so its last step can read the scene state and pick the answer for it
    /// synchronously, with no await between that read and the request starting. Nil when the request
    /// may go in that state.
    ///
    /// `revision` is the gate's policy revision (`OutboundGate.revision`) read before the snapshot.
    /// The last step checks it is still current (`OutboundGate.isCurrent`) and refuses with
    /// `policyChanged` when it is not, so no decision uses a permission withdrawn in between.
    public struct Verdicts: Sendable, Equatable {
        public let foreground: OutboundRefusal?
        public let background: OutboundRefusal?
        public let revision: UInt64
        /// The gate's holds counter (`OutboundGate.holds`) read with `revision`.
        public let holds: UInt64

        public init(foreground: OutboundRefusal?, background: OutboundRefusal?, revision: UInt64 = 0, holds: UInt64 = 0) {
            self.foreground = foreground
            self.background = background
            self.revision = revision
            self.holds = holds
        }

        public func refusal(inForeground: Bool) -> OutboundRefusal? { inForeground ? foreground : background }
    }

    public let policies: @Sendable () async -> [Feature: FeaturePolicy]
    public let marks: any PrivacyMarks
    /// A counter that changes whenever anything the gate reads may have changed: the feature switches,
    /// the model list (including the live lists from discovery) or the Private marks. It must only
    /// ever move forward, so a stale revision never becomes current again. It is read synchronously, on the main actor at the final
    /// decision, so it must be cheap and must not block. Keeper passes `AssistantLibrary.settingsRevision`;
    /// phase 2b must change it whenever a Private mark changes. The default never changes, for gates
    /// whose inputs are fixed, such as tests.
    public let revision: @Sendable () -> UInt64
    /// A counter that changes whenever a Private mark still being written is held or released
    /// (`PendingPrivateMarks.generation`). Kept apart from `revision`, which model lists are stamped
    /// with, so a held mark makes a decision stale without making the model list stale.
    public let holds: @Sendable () -> UInt64

    public init(policies: @escaping @Sendable () async -> [Feature: FeaturePolicy], marks: any PrivacyMarks,
                revision: @escaping @Sendable () -> UInt64 = { 0 }, holds: @escaping @Sendable () -> UInt64 = { 0 }) {
        self.policies = policies
        self.marks = marks
        self.revision = revision
        self.holds = holds
    }

    /// Whether nothing the verdicts were derived from has changed since they were taken: neither the
    /// revision nor the Private marks still being written.
    public func isCurrent(_ verdicts: Verdicts) -> Bool { revision() == verdicts.revision && holds() == verdicts.holds }

    /// Nil when the request may go. Locality is computed from the address, never from the config.
    public func check(provider: ProviderSpec, url: URL, purpose: Purpose) async -> OutboundRefusal? {
        let refusal = await verdicts(provider: provider, url: url, purpose: purpose).foreground
        if let refusal { AILog.notice(.gate, "request refused", .refusal(refusal)) }
        return refusal
    }

    /// `check` for the request as made (`foreground`) and for the same request in the background,
    /// both from one snapshot: the switches are read at most once and the Private marks at most once,
    /// so the two answers can never mix policy revisions. A background request is the same in both.
    /// Nothing is logged here: the caller logs the refusal it acts on, for the state it read.
    ///
    /// A provider read from Assistant Library is bound to the revision its model list was read under
    /// (`ProviderSpec.catalogRevision`). The verdicts carry that revision, so `isCurrent` holds only
    /// while neither the provider's model list nor anything the gate read has changed since. A provider
    /// whose revision is already stale is refused with `policyChanged` at once: the provider and model
    /// were chosen from a list that no longer holds, and nothing is sent through them, retries included.
    public func verdicts(provider: ProviderSpec, url: URL, purpose: Purpose) async -> Verdicts {
        // Read before the snapshot: a change while it is taken leaves the snapshot stale, never current.
        let current = revision()
        let holds = holds()
        let revision = provider.catalogRevision ?? current
        func both(_ refusal: OutboundRefusal?) -> Verdicts { Verdicts(foreground: refusal, background: refusal, revision: revision, holds: holds) }
        guard revision == current else { return both(.policyChanged) }
        guard let base = provider.baseURL, Self.sameEndpoint(url, base) else { return both(.hostNotInConfig) }
        guard let host = HostLocality.host(of: url) else { return both(.hostNotInConfig) }
        let locality = HostLocality.classify(host: host)
        switch url.scheme?.lowercased() {
        case "https": break
        case "http": guard locality == .homeNetwork else { return both(.insecureScheme) }
        default: return both(.hostNotInConfig)
        }
        switch purpose {
        case .setup(let background):
            return Verdicts(foreground: background ? .setupNotForeground : nil, background: .setupNotForeground, revision: revision, holds: holds)
        case .feature(let feature, let background, let sources):
            guard locality.leavesPhone else { return both(nil) }
            let policy = await policies()[feature] ?? .onDeviceOnly
            guard policy.allows(locality) else { return both(.featureNotAllowed) }
            let backgroundRefusal: OutboundRefusal? = policy.allowOffDeviceInBackground ? nil : .backgroundNotAllowed
            if background, let backgroundRefusal { return both(backgroundRefusal) }
            let privacy: OutboundRefusal?
            switch sources {
            case .ownerTextOnly:
                privacy = nil
            case .unknown:
                privacy = .privateMaterial
            case .recordings(let ids):
                // Derived text with no known source counts as Private. Imported Limitless history never
                // leaves the phone, alone or mixed with recordings, whatever the marks say (phase 6a).
                if ids.isEmpty || ImportedHistorySource.containsImported(ids) {
                    privacy = .privateMaterial
                } else {
                    privacy = await marks.privateRecordings(among: ids).isEmpty ? nil : .privateMaterial
                }
            }
            return Verdicts(foreground: privacy, background: backgroundRefusal ?? privacy, revision: revision, holds: holds)
        }
    }

    /// Same scheme, host and port, and a path under the configured base path.
    static func sameEndpoint(_ url: URL, _ base: URL) -> Bool {
        guard url.scheme?.lowercased() == base.scheme?.lowercased(),
              HostLocality.host(of: url) == HostLocality.host(of: base),
              effectivePort(url) == effectivePort(base),
              url.user == nil, url.password == nil else { return false }
        let basePath = base.path.hasSuffix("/") ? base.path : base.path + "/"
        let path = url.path.hasSuffix("/") ? url.path : url.path + "/"
        return path.hasPrefix(basePath)
    }

    private static func effectivePort(_ url: URL) -> Int? {
        url.port ?? (url.scheme?.lowercased() == "https" ? 443 : url.scheme?.lowercased() == "http" ? 80 : nil)
    }
}
