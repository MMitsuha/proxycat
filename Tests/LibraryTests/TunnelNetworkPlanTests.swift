import Foundation
import Testing
@testable import Library

/// The tunnel scope decides what the Network Extension claims from the
/// system. A full session takes the default route, IPv6 and DNS; a
/// loopback-only session claims nothing but `10.7.0.1`, so the device keeps
/// resolving names through whatever DNS profile it already has and routes
/// all other traffic itself.
@Suite struct TunnelNetworkPlanTests {
    @Test func fullTunnelClaimsEverything() {
        let plan = TunnelNetworkPlan.fullTunnel

        #expect(!plan.isLoopbackOnly)
        #expect(plan.includesDefaultIPv4Route)
        #expect(!plan.includesLocalDevVPNLoopbackRoute)
        #expect(plan.installsIPv6Settings)
        #expect(plan.installsDNSSettings)
        #expect(!plan.hidesVPNBadge)
    }

    @Test func loopbackRouteKeepsFullScope() {
        // Opting into the route must not change anything else about a
        // normal session.
        let plan = TunnelNetworkPlan(
            enableLocalDevVPNLoopback: true,
            loopbackOnlyMode: false,
            hideVPNIcon: false
        )

        #expect(!plan.isLoopbackOnly)
        #expect(plan.includesDefaultIPv4Route)
        #expect(plan.includesLocalDevVPNLoopbackRoute)
        #expect(plan.installsIPv6Settings)
        #expect(plan.installsDNSSettings)
    }

    @Test func loopbackOnlyDropsDefaultRouteIPv6AndDNS() {
        let plan = TunnelNetworkPlan(
            enableLocalDevVPNLoopback: true,
            loopbackOnlyMode: true,
            hideVPNIcon: false
        )

        #expect(plan.isLoopbackOnly)
        #expect(!plan.includesDefaultIPv4Route)
        #expect(plan.includesLocalDevVPNLoopbackRoute)
        #expect(!plan.installsIPv6Settings)
        #expect(!plan.installsDNSSettings)
    }

    @Test func loopbackOnlyImpliesItsOnlyRoute() {
        // The mode is meaningless without the address it exists for. The
        // settings model turns the other switch on, and the plan agrees
        // even for a file edited by hand.
        let plan = TunnelNetworkPlan(
            enableLocalDevVPNLoopback: false,
            loopbackOnlyMode: true,
            hideVPNIcon: false
        )

        #expect(plan.includesLocalDevVPNLoopbackRoute)
        #expect(!plan.includesDefaultIPv4Route)
    }

    @Test func loopbackOnlySkipsTheBadgeExclusion() throws {
        // The exclusion hides a default route the tunnel would otherwise
        // claim; this mode claims none, so the two addresses are not
        // installed at all.
        let plan = TunnelNetworkPlan(
            enableLocalDevVPNLoopback: true,
            loopbackOnlyMode: true,
            hideVPNIcon: true
        )

        #expect(!plan.hidesVPNBadge)
    }

    @Test func loopbackAddressKeepsTheLocalDevVPNConvention() {
        #expect(TunnelNetworkPlan.localDevVPNLoopbackAddress == "10.7.0.1")
        #expect(TunnelNetworkPlan.localDevVPNLoopbackSubnetMask == "255.255.255.255")
    }
}
