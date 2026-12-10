import Foundation

/// Routing choices for one tunnel session, derived from `RuntimeSettings`.
///
/// Network Extension routes are installed once when a session starts and
/// cannot change while it runs, so the decision belongs here instead of
/// inside the provider. Keeping it a plain value also lets the unit tests
/// cover the split-tunnel cases: `NetworkExtension` is unavailable to the
/// test host, but this type is not.
public struct TunnelNetworkPlan: Equatable, Sendable {
    /// Nonstandard address LocalDevVPN clients such as SideStore dial to
    /// reach a service running on this device.
    public static let localDevVPNLoopbackAddress = "10.7.0.1"
    public static let localDevVPNLoopbackSubnetMask = "255.255.255.255"

    /// A session that carries all traffic, with no LocalDevVPN handling.
    public static let fullTunnel = TunnelNetworkPlan(
        enableLocalDevVPNLoopback: false,
        loopbackOnlyMode: false,
        hideVPNIcon: false
    )

    /// True while the tunnel carries nothing but the LocalDevVPN address.
    public let isLoopbackOnly: Bool
    /// Claim the IPv4 default route from the system.
    public let includesDefaultIPv4Route: Bool
    /// Install `10.7.0.1/32` ahead of the other IPv4 routes.
    public let includesLocalDevVPNLoopbackRoute: Bool
    /// Install an IPv6 address and default route.
    public let installsIPv6Settings: Bool
    /// Point the system resolver at the tunnel's own DNS servers.
    public let installsDNSSettings: Bool
    /// Exclude `0.0.0.0/31` and `::/127` to drop the status bar VPN badge.
    public let hidesVPNBadge: Bool

    public init(enableLocalDevVPNLoopback: Bool, loopbackOnlyMode: Bool, hideVPNIcon: Bool) {
        // Loopback-only mode implies the loopback route: a tunnel that
        // claimed neither the default route nor 10.7.0.1 would carry
        // nothing at all.
        let carriesLoopback = enableLocalDevVPNLoopback || loopbackOnlyMode
        isLoopbackOnly = loopbackOnlyMode
        includesDefaultIPv4Route = !loopbackOnlyMode
        includesLocalDevVPNLoopbackRoute = carriesLoopback
        installsIPv6Settings = !loopbackOnlyMode
        installsDNSSettings = !loopbackOnlyMode
        // 0.0.0.0/31 and ::/127 only exist to hide the badge on a session
        // that claims the default route; a loopback-only session claims
        // none, so the exclusion would be dead weight.
        hidesVPNBadge = hideVPNIcon && !loopbackOnlyMode
    }
}
