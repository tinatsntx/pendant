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
    }

    public let policies: @Sendable () async -> [Feature: FeaturePolicy]
    public let marks: any PrivacyMarks

    public init(policies: @escaping @Sendable () async -> [Feature: FeaturePolicy], marks: any PrivacyMarks) {
        self.policies = policies
        self.marks = marks
    }

    /// Nil when the request may go. Locality is computed from the address, never from the config.
    public func check(provider: ProviderSpec, url: URL, purpose: Purpose) async -> OutboundRefusal? {
        let refusal = await decide(provider: provider, url: url, purpose: purpose)
        if let refusal { AILog.notice(.gate, "request refused", .refusal(refusal)) }
        return refusal
    }

    private func decide(provider: ProviderSpec, url: URL, purpose: Purpose) async -> OutboundRefusal? {
        guard let base = provider.baseURL, Self.sameEndpoint(url, base) else { return .hostNotInConfig }
        guard let host = HostLocality.host(of: url) else { return .hostNotInConfig }
        let locality = HostLocality.classify(host: host)
        switch url.scheme?.lowercased() {
        case "https": break
        case "http": guard locality == .homeNetwork else { return .insecureScheme }
        default: return .hostNotInConfig
        }
        switch purpose {
        case .setup(let background):
            return background ? .setupNotForeground : nil
        case .feature(let feature, let background, let sources):
            guard locality.leavesPhone else { return nil }
            let policy = await policies()[feature] ?? .onDeviceOnly
            guard policy.allows(locality) else { return .featureNotAllowed }
            guard !background || policy.allowOffDeviceInBackground else { return .backgroundNotAllowed }
            switch sources {
            case .ownerTextOnly:
                return nil
            case .unknown:
                return .privateMaterial
            case .recordings(let ids):
                // Derived text with no known source counts as Private.
                guard !ids.isEmpty else { return .privateMaterial }
                return await marks.privateRecordings(among: ids).isEmpty ? nil : .privateMaterial
            }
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
