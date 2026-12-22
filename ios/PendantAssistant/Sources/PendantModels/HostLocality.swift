import Foundation

/// Classifies an endpoint by its host (§4.2). The config cannot declare an endpoint local:
/// only loopback, link-local, private-range addresses and `.local` / `.home.arpa` names count as
/// the home network. Everything else, including single-label names that a DNS search domain could
/// resolve anywhere, carrier-grade NAT ranges and the Tailscale IPv6 prefix, is treated as cloud.
public enum HostLocality {
    public static func host(of url: URL) -> String? {
        guard var host = url.host, !host.isEmpty else { return nil }
        if host.hasPrefix("["), host.hasSuffix("]") { host = String(host.dropFirst().dropLast()) }
        return host.lowercased()
    }

    public static func classify(_ url: URL?) -> Locality {
        guard let url, let host = host(of: url) else { return .cloud }
        return classify(host: host)
    }

    public static func classify(host rawHost: String) -> Locality {
        var host = rawHost.lowercased()
        if host.hasSuffix(".") { host.removeLast() }
        if host == "localhost" || host.hasSuffix(".local") || host.hasSuffix(".home.arpa") { return .homeNetwork }
        if let octets = ipv4(host) { return isPrivate(octets) ? .homeNetwork : .cloud }
        if host.contains(":") { return isPrivateIPv6(host) ? .homeNetwork : .cloud }
        return .cloud
    }

    static func ipv4(_ host: String) -> [Int]? {
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return nil }
        var octets: [Int] = []
        for part in parts {
            guard (1...3).contains(part.count), part.allSatisfy(\.isASCII), let value = Int(part), (0...255).contains(value),
                  part == "0" || !part.hasPrefix("0") else { return nil }
            octets.append(value)
        }
        return octets
    }

    private static func isPrivate(_ octets: [Int]) -> Bool {
        switch (octets[0], octets[1]) {
        case (10, _), (127, _), (192, 168), (169, 254): true
        case (172, let second): (16...31).contains(second)
        default: false
        }
    }

    private static func isPrivateIPv6(_ host: String) -> Bool {
        let address = host.split(separator: "%", maxSplits: 1).first.map(String.init) ?? host
        if address == "::1" { return true }
        // IPv4-mapped addresses follow the IPv4 rules.
        if address.hasPrefix("::ffff:"), let octets = ipv4(String(address.dropFirst("::ffff:".count))) {
            return isPrivate(octets)
        }
        let groups = address.split(separator: ":", maxSplits: 3, omittingEmptySubsequences: false)
        // Tailscale's fd7a:115c:a1e0::/48 is a VPN range, even though it falls inside fc00::/7.
        if groups.prefix(3).elementsEqual(["fd7a", "115c", "a1e0"]) { return false }
        guard let first = groups.first,
              (1...4).contains(first.count), let value = Int(first, radix: 16) else { return false }
        let hextet = value   // "fd" is 0x00fd: groups drop leading zeros, not trailing ones.
        return hextet & 0xfe00 == 0xfc00 || hextet & 0xffc0 == 0xfe80   // fc00::/7 unique local, fe80::/10 link-local
    }
}
