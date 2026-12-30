/// Wire format from the meow-rs profile adapter. The provider installs this plan once per session.
public struct TunnelNetworkPlan: Decodable, Sendable {
    public struct IPv4Route: Decodable, Sendable {
        public let address: String
        public let mask: String
    }

    public struct IPv6Route: Decodable, Sendable {
        public let address: String
        public let bits: Int
    }

    public let scoped: Bool
    public let ipv4: [IPv4Route]
    public let ipv6: [IPv6Route]
    public let hideBadge: Bool
    public let installDns: Bool

    public static let full = Self(
        scoped: false,
        ipv4: [.init(address: "0.0.0.0", mask: "0.0.0.0")],
        ipv6: [.init(address: "::", bits: 0)],
        hideBadge: false,
        installDns: true
    )
}
