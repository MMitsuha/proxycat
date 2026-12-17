package libmihomo

import (
	"net/netip"
	"testing"

	"github.com/metacubex/mihomo/component/dialer"
)

func TestTunnelEgressFollowsUplinkAndReleasesFinder(t *testing.T) {
	previous := dialer.DefaultInterfaceFinder.Swap(nil)
	defer dialer.DefaultInterfaceFinder.Store(previous)
	defer SetTunnelUplink(tunnelUplink.Load())
	if tunnelSockets != nil {
		t.Fatal("unexpected active tunnel")
	}
	tunnelSockets = newOutboundSockets()
	tunnelSockets.install()
	defer clearTunnelSockets()
	finder := dialer.DefaultInterfaceFinder.Load()
	if finder != tunnelSockets {
		t.Fatal("did not install tunnel finder")
	}
	for _, tc := range []struct{ uplink, want string }{
		{"en0", "en0"}, {"en7", "en7"}, {"", "<invalid>"},
		{"utun4", "<invalid>"}, {"lo0", "<invalid>"}, {"en0", "en0"},
	} {
		SetTunnelUplink(tc.uplink)
		for _, addr := range []netip.Addr{tunInet4.Addr(), tunInet6.Addr()} {
			if got := tunnelSockets.uplinkFor(addr); got != tc.want {
				t.Errorf("source %s uplink %q: got %q, want %q", addr, tc.uplink, got, tc.want)
			}
		}
	}
	for _, source := range []string{"192.0.2.7", "2001:db8::3", "198.18.0.22", "fd00:7f::5"} {
		if tunnelSockets.uplinkFor(netip.MustParseAddr(source)) != "" {
			t.Errorf("overrode a different route through %s", source)
		}
	}
	for _, local := range []string{"::", "::1", "127.0.0.1", "fe80::1", "224.0.0.1"} {
		if finder.FindInterfaceName(netip.MustParseAddr(local)) != "" {
			t.Errorf("overrode local route to %s", local)
		}
	}
	clearTunnelSockets()
	if dialer.DefaultInterfaceFinder.Load() != nil || tunnelUplink.Load() != "" {
		t.Fatal("retained a stale uplink or interface finder after stop")
	}
	tunnelSockets = newOutboundSockets()
	dialer.DefaultInterfaceFinder.Store(finder)
	tunnelSockets.install()
	clearTunnelSockets()
	if dialer.DefaultInterfaceFinder.Load() != finder {
		t.Fatal("overrode another listener's finder")
	}
}
