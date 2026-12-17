//go:build darwin && !ios

package libmihomo

import (
	"context"
	"net"
	"net/netip"
	"syscall"
	"testing"

	"github.com/metacubex/mihomo/component/dialer"
	"github.com/metacubex/mihomo/tunnel"
)

// Simulate an OS route pointing at utun. Use the loopback index as the
// stand-in uplink so no test requires a physical adapter or sends a packet.
type testTunnelRoute struct{ *outboundSockets }

func (r *testTunnelRoute) FindInterfaceName(dst netip.Addr) string {
	if dst.Is6() {
		return r.uplinkFor(tunInet6.Addr())
	}
	return r.uplinkFor(tunInet4.Addr())
}

func TestTunnelEgressBindsDNSBeforeFirstPacket(t *testing.T) {
	lo, err := net.InterfaceByName("lo0")
	if err != nil {
		t.Fatal(err)
	}
	defer tunnelUplink.Store(tunnelUplink.Load())
	tunnelUplink.Store(lo.Name)
	previous := dialer.DefaultInterfaceFinder.Swap(&testTunnelRoute{newOutboundSockets()})
	defer dialer.DefaultInterfaceFinder.Store(previous)
	dns := tunnel.NewDNSDialer(nil, nil, "")
	for _, tt := range []struct {
		network, server string
		proto, option   int
	}{
		{"udp4", "192.0.2.1:53", syscall.IPPROTO_IP, syscall.IP_BOUND_IF},
		{"udp6", "[2001:db8::1]:53", syscall.IPPROTO_IPV6, syscall.IPV6_BOUND_IF},
	} {
		pc, err := dns.ListenPacket(context.Background(), tt.network, tt.server)
		if err != nil {
			t.Fatal(err)
		}
		defer pc.Close()
		raw, err := pc.(*net.UDPConn).SyscallConn()
		if err != nil {
			t.Fatal(err)
		}
		var bound int
		if controlErr := raw.Control(func(fd uintptr) {
			bound, err = syscall.GetsockoptInt(int(fd), tt.proto, tt.option)
		}); controlErr != nil {
			t.Fatal(controlErr)
		}
		if err != nil || bound != lo.Index {
			t.Errorf("%s bound to %d, want %d: %v", tt.network, bound, lo.Index, err)
		}
	}
}
