package libmihomo

import (
	"bufio"
	"context"
	"errors"
	"fmt"
	"net"
	"net/http"
	"net/netip"
	"testing"
	"time"

	"github.com/metacubex/mihomo/component/loopback"
	C "github.com/metacubex/mihomo/constant"
	"github.com/metacubex/sing/common"
)

func TestTunnelDetectsRecapturedProxySockets(t *testing.T) {
	t.Setenv("SKIP_SYSTEM_IPV6_CHECK", "true")
	server, err := net.ListenTCP("tcp4", &net.TCPAddr{IP: net.IPv4(127, 0, 0, 1)})
	if err != nil {
		t.Fatal(err)
	}
	defer server.Close()
	target := server.Addr().(*net.TCPAddr)
	profile := fmt.Sprintf(`
proxies:
  - {name: node, type: ss, server: 127.0.0.1, port: %d, cipher: aes-128-gcm, password: example, udp: true}
proxy-groups:
  - {name: group, type: select, proxies: [node]}
rules: ['MATCH,group']
`, target.Port)
	sockets := newOutboundSockets()
	previousFd, previousSockets := pendingFd, tunnelSockets
	pendingFd, tunnelSockets = 7, sockets // prepare only, no TUN opened
	t.Cleanup(func() { pendingFd, tunnelSockets = previousFd, previousSockets })
	load := func() map[string]C.Proxy {
		t.Helper()
		cfg, err := prepareConfig([]byte(profile), defaultSettings())
		if err != nil {
			t.Fatal(err)
		}
		return cfg.Proxies
	}
	proxies := load()
	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()
	original := &C.Metadata{Type: C.TUN, NetWork: C.TCP, SrcIP: tunInet4.Addr(), SrcPort: 12222, DstIP: netip.MustParseAddr("192.0.2.1"), DstPort: 443}
	conn, err := proxies["group"].DialContext(ctx, original)
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close()
	local := conn.LocalAddr().(*net.TCPAddr).AddrPort()
	returned := &C.Metadata{
		Type: C.TUN, NetWork: C.TCP, SrcIP: local.Addr(), SrcPort: local.Port(),
		RawDstAddr: target, DstIP: original.DstIP, DstPort: original.DstPort,
	}
	// Route the returning connection through a different adapter after a reload.
	reloaded := load()
	if extra, err := reloaded["node"].DialContext(ctx, returned); !errors.Is(err, loopback.ErrReject) {
		if extra != nil {
			extra.Close()
		}
		t.Fatalf("recaptured TCP reached the proxy again: %v", err)
	}
	if err := conn.Close(); err != nil {
		t.Fatal(err)
	}
	if err := sockets.check(returned); err != nil {
		t.Fatal("closed TCP socket still blocked")
	}

	original.NetWork = C.UDP
	packet, err := proxies["group"].ListenPacketContext(ctx, original)
	if err != nil {
		t.Fatal(err)
	}
	defer packet.Close()
	udp, ok := common.Cast[*net.UDPConn](packet)
	if !ok {
		t.Fatal("missing UDP socket")
	}
	returned = &C.Metadata{
		Type: C.TUN, NetWork: C.UDP, SrcIP: tunInet4.Addr(), SrcPort: uint16(udp.LocalAddr().(*net.UDPAddr).Port),
		RawDstAddr: net.UDPAddrFromAddrPort(target.AddrPort()),
	}
	if extra, err := reloaded["node"].ListenPacketContext(ctx, returned); !errors.Is(err, loopback.ErrReject) {
		if extra != nil {
			extra.Close()
		}
		t.Fatalf("recaptured UDP reached the proxy again: %v", err)
	}
	packet.Close()
	if err := sockets.check(returned); err != nil {
		t.Fatal("closed UDP socket still blocked")
	}
}

func TestTunnelLoopbackRequiresSameLiveTransport(t *testing.T) {
	sockets := newOutboundSockets()
	f := socketFlow{C.TCP, netip.MustParseAddrPort("[fd00:7f::1]:2222"), netip.MustParseAddrPort("[2001:db8::1]:443")}
	first, second := sockets.track(f), sockets.track(f)
	first()
	m := C.Metadata{Type: C.TUN, NetWork: C.TCP, SrcIP: f.source.Addr(), SrcPort: f.source.Port(), DstIP: f.destination.Addr(), DstPort: f.destination.Port()}
	if err := sockets.check(&m); !errors.Is(err, loopback.ErrReject) {
		t.Fatalf("missed shared transport after one stream closed: %v", err)
	}
	for _, change := range []func(*C.Metadata){
		func(m *C.Metadata) { m.SrcPort++ },
		func(m *C.Metadata) { m.DstPort++ },
		func(m *C.Metadata) { m.SrcIP = m.SrcIP.Next() },
		func(m *C.Metadata) { m.DstIP = m.DstIP.Next() },
		func(m *C.Metadata) { m.NetWork = C.UDP },
		func(m *C.Metadata) { m.Type = C.INNER },
	} {
		other := m
		change(&other)
		if err := sockets.check(&other); err != nil {
			t.Errorf("blocked unrelated flow %+v: %v", other, err)
		}
	}
	second()
	if len(sockets.live) != 0 {
		t.Fatal("socket retained after final close")
	}
}

// CONNECT waits for the server's response before returning a C.Conn. Simulate
// the request coming back through TUN during that wait, before the live map
// can know about the transport. Use real outstanding HTTP proxy dials.
func TestTunnelBoundsRecursiveCONNECT(t *testing.T) {
	t.Setenv("SKIP_SYSTEM_IPV6_CHECK", "true")
	server, err := net.ListenTCP("tcp4", &net.TCPAddr{IP: net.IPv4(127, 0, 0, 1)})
	if err != nil {
		t.Fatal(err)
	}
	defer server.Close()
	deadline := time.Now().Add(5 * time.Second)
	server.SetDeadline(deadline)
	ctx, cancel := context.WithDeadline(context.Background(), deadline)
	defer cancel()
	target := server.Addr().(*net.TCPAddr)
	profile := fmt.Sprintf(`
proxies:
  - {name: node, type: http, server: 127.0.0.1, port: %d}
proxy-groups:
  - {name: group, type: select, proxies: [node]}
rules: ['MATCH,group']
`, target.Port)
	cfg, err := prepareConfig([]byte(profile), defaultSettings())
	if err != nil {
		t.Fatal(err)
	}
	sockets := newOutboundSockets()
	sockets.guard(cfg.Proxies)
	group := cfg.Proxies["group"]
	// Ordinary requests to a different endpoint via the very same node
	// may exceed the recursion threshold. All should reach the server.
	for _, recursive := range []bool{false, true, false} {
		total := maxPendingSelfDials * 2
		dst := &net.TCPAddr{IP: net.IPv4(192, 0, 2, 10), Port: target.Port}
		if recursive {
			total = maxPendingSelfDials
			dst = target
		}
		results := make(chan error, total)
		var peers []*net.TCPConn
		for i := range total {
			m := &C.Metadata{Type: C.TUN, NetWork: C.TCP, SrcIP: tunInet4.Addr(), SrcPort: uint16(12000 + i), DstIP: dst.AddrPort().Addr(), DstPort: uint16(dst.Port), RawDstAddr: dst}
			go func() {
				conn, err := group.DialContext(ctx, m)
				if conn != nil {
					conn.Close()
				}
				results <- err
			}()
			peer, err := server.AcceptTCP()
			if err != nil {
				t.Fatal(err)
			}
			peer.SetDeadline(deadline)
			req, err := http.ReadRequest(bufio.NewReader(peer))
			if err != nil {
				peer.Close()
				t.Fatal(err)
			}
			req.Body.Close()
			requested, err := netip.ParseAddrPort(req.Host)
			if req.Method != http.MethodConnect || err != nil || socketEndpoint(requested) != socketEndpoint(dst.AddrPort()) {
				peer.Close()
				t.Fatalf("unexpected proxy request: %s %s", req.Method, req.Host)
			}
			peers = append(peers, peer)
		}
		if recursive {
			m := &C.Metadata{Type: C.TUN, NetWork: C.TCP, RawDstAddr: target, DstIP: target.AddrPort().Addr(), DstPort: uint16(target.Port)}
			if _, err := group.DialContext(ctx, m); !errors.Is(err, loopback.ErrReject) {
				t.Errorf("nested handshake was allowed: %v", err)
			}
		}
		for _, peer := range peers {
			if !recursive {
				if _, err := peer.Write([]byte("HTTP/1.1 200 Connection Established\r\n\r\n")); err != nil {
					t.Error(err)
				}
			}
			peer.Close()
		}
		for range total {
			if err := <-results; (recursive && !errors.Is(err, loopback.ErrReject)) || (!recursive && err != nil) {
				t.Fatalf("wrong retry decision for recursive=%t: %v", recursive, err)
			}
		}
		if len(sockets.pending) != 0 || len(sockets.live) != 0 {
			t.Fatal("leaked handshake or socket")
		}
	}
}
