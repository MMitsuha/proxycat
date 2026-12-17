package libmihomo

import (
	"net"
	"net/netip"
	"strings"

	"github.com/metacubex/mihomo/component/dialer"
	"github.com/metacubex/mihomo/component/iface"
	"github.com/metacubex/mihomo/log"
)

// NWPathMonitor supplies the active uplink before Start and on path changes.
// Only a running macOS packet tunnel installs the finder in mihomo.
var tunnelUplink atomicString

// SetTunnelUplink updates the fallback for sockets that would enter our own
// utun. An unsatisfied path or an ambiguous interface clears the fallback.
func SetTunnelUplink(name string) {
	if strings.HasPrefix(name, "utun") || strings.HasPrefix(name, "lo") {
		name = ""
	}
	if name != tunnelUplink.Load() {
		iface.FlushCache()
		tunnelUplink.Store(name)
	}
}

func (s *outboundSockets) install() {
	if !dialer.DefaultInterfaceFinder.CompareAndSwap(nil, s) {
		log.Warnln("[TUN] keeping an existing outbound interface finder")
	}
}

// Called under startMu, after the listener stops issuing dials.
func clearTunnelSockets() {
	if tunnelSockets != nil {
		dialer.DefaultInterfaceFinder.CompareAndSwap(tunnelSockets, nil)
		tunnelSockets = nil
		SetTunnelUplink("")
	}
}

// FindInterfaceName runs before connect, including DNS, health checks and
// proxy handshakes. Explicit per-node bindings take precedence in mihomo.
// Preserve the system route for local, split-tunnel and other VPN traffic.
func (s *outboundSockets) FindInterfaceName(destination netip.Addr) string {
	dst := destination.Unmap()
	if !dst.IsGlobalUnicast() {
		return ""
	}
	// A connected UDP socket selects a source address without sending a
	// packet. Use the OS dialer directly to avoid recursing into mihomo.
	probe, err := net.DialUDP("udp", nil, net.UDPAddrFromAddrPort(netip.AddrPortFrom(dst, 9)))
	if err != nil {
		return ""
	}
	source := probe.LocalAddr().(*net.UDPAddr).AddrPort().Addr().Unmap()
	_ = probe.Close()
	return s.uplinkFor(source)
}

func (s *outboundSockets) uplinkFor(source netip.Addr) string {
	if source != tunInet4.Addr() && source != tunInet6.Addr() {
		return ""
	}
	if name := tunnelUplink.Load(); name != "" {
		return name
	}
	// Same fail-closed convention as mihomo's auto-detect-interface finder.
	// Never retry an already known recursive route without a binding.
	return "<invalid>"
}
