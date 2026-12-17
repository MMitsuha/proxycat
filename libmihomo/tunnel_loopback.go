package libmihomo

import (
	"context"
	"fmt"
	"net"
	"net/netip"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"

	"github.com/metacubex/mihomo/common/callback"
	"github.com/metacubex/mihomo/component/loopback"
	C "github.com/metacubex/mihomo/constant"
	"github.com/metacubex/sing/common"
)

// The core's DIRECT detector is per adapter. On macOS a packet sent to
// a proxy can come back through utun and select another proxy (or the
// same group) indefinitely. Share the live transport endpoints across
// all routes in this session, including groups and hot reloads.
type outboundSockets struct {
	mu      sync.Mutex
	live    map[socketFlow]int
	pending map[dialTarget]int
}

type socketFlow struct {
	network             C.NetWork
	source, destination netip.AddrPort
}

type dialTarget struct {
	network     C.NetWork
	destination netip.AddrPort
}

func socketEndpoint(a netip.AddrPort) netip.AddrPort {
	return netip.AddrPortFrom(a.Addr().Unmap(), a.Port())
}

func newOutboundSockets() *outboundSockets {
	return &outboundSockets{live: make(map[socketFlow]int), pending: make(map[dialTarget]int)}
}

func (s *outboundSockets) guard(proxies map[string]C.Proxy) {
	for name, proxy := range proxies {
		proxies[name] = &guardedProxy{Proxy: proxy, sockets: s}
	}
}

type guardedProxy struct {
	C.Proxy
	sockets   *outboundSockets
	loopEpoch atomic.Uint64
}

// Sniffing and redir-host can change the routing destination.
func packetDestination(m *C.Metadata) netip.AddrPort {
	if dst, ok := m.RawDstAddr.(interface{ AddrPort() netip.AddrPort }); ok {
		return socketEndpoint(dst.AddrPort())
	}
	return m.AddrPort()
}

func (s *outboundSockets) check(m *C.Metadata) error {
	if m.Type != C.TUN {
		return nil
	}
	f := socketFlow{m.NetWork, m.SourceAddrPort(), packetDestination(m)}
	s.mu.Lock()
	found := s.live[f] > 0
	s.mu.Unlock()
	if found {
		// The tunnel retry loop recognizes this sentinel and stops immediately.
		return fmt.Errorf("%w: macOS TUN recaptured an outbound %s socket", loopback.ErrReject, m.NetWork)
	}
	return nil
}

// A CONNECT or TLS proxy may wait for a reply before exposing its socket.
// If its transport loops through the same proxy, every new handshake then
// waits on the next. Bound this chain even if the interface hint was absent.
// Count only simultaneous handshakes, never established connections.
const maxPendingSelfDials = 16

func (p *guardedProxy) beginDial(m *C.Metadata) (func(*error), error) {
	if err := p.sockets.check(m); err != nil || m.Type != C.TUN {
		return nil, err
	}
	dst := packetDestination(m)
	if !dst.IsValid() || dst.Port() == 0 {
		return nil, nil
	}
	s := p.sockets
	key := dialTarget{m.NetWork, dst}
	epoch := p.loopEpoch.Load()
	s.mu.Lock()
	s.pending[key]++
	suspect := s.pending[key] > maxPendingSelfDials
	s.mu.Unlock()
	done := func(err *error) {
		s.mu.Lock()
		if s.pending[key]--; s.pending[key] == 0 {
			delete(s.pending, key)
		}
		s.mu.Unlock()
		// The first CONNECT targets the requested site, not the proxy.
		// Suppress retries of failed handshakes that overlapped a loop on
		// this route. Subsequent dials immediately use the new epoch.
		if err != nil && *err != nil && p.loopEpoch.Load() != epoch {
			*err = fmt.Errorf("%w: macOS TUN recursive handshake: %v", loopback.ErrReject, *err)
		}
	}
	if suspect && p.targetsSelf(m, dst) {
		p.loopEpoch.Add(1)
		done(nil)
		return nil, fmt.Errorf("%w: macOS TUN repeated handshakes to the proxy itself", loopback.ErrReject)
	}
	return done, nil
}

// Inspect a group without touching it or initiating DNS resolution. Many
// concurrent requests to a normal destination must still pass.
func (p *guardedProxy) targetsSelf(m *C.Metadata, dst netip.AddrPort) bool {
	proxy := p.Proxy
	for depth := 0; proxy != nil && depth < 32; depth++ {
		if host, port, err := net.SplitHostPort(proxy.Addr()); err == nil && port == strconv.Itoa(int(dst.Port())) {
			if addr, err := netip.ParseAddr(host); err == nil {
				return addr.Unmap() == dst.Addr()
			}
			return strings.EqualFold(host, m.Host) || strings.EqualFold(host, m.SniffHost)
		}
		proxy = proxy.Unwrap(m, false)
	}
	return false
}

func (s *outboundSockets) track(f socketFlow) func() {
	f.source = socketEndpoint(f.source)
	f.destination = socketEndpoint(f.destination)
	s.mu.Lock()
	s.live[f]++
	s.mu.Unlock()
	// Multiple logical connections can share a transport.
	return func() {
		s.mu.Lock()
		defer s.mu.Unlock()
		if s.live[f]--; s.live[f] == 0 {
			delete(s.live, f)
		}
	}
}

func (p *guardedProxy) DialContext(ctx context.Context, m *C.Metadata) (conn C.Conn, err error) {
	done, err := p.beginDial(m)
	if err != nil {
		return nil, err
	}
	if done != nil {
		defer done(&err)
	}
	c, err := p.Proxy.DialContext(ctx, m)
	if err != nil || c == nil {
		return c, err
	}
	if tcp, ok := common.Cast[*net.TCPConn](c); ok && tcp != nil {
		src, _ := tcp.LocalAddr().(*net.TCPAddr)
		dst, _ := tcp.RemoteAddr().(*net.TCPAddr)
		if src != nil && dst != nil {
			return callback.NewCloseCallbackConn(c, p.sockets.track(socketFlow{C.TCP, src.AddrPort(), dst.AddrPort()})), nil
		}
	}
	return c, nil
}

func (p *guardedProxy) ListenPacketContext(ctx context.Context, m *C.Metadata) (conn C.PacketConn, err error) {
	done, err := p.beginDial(m)
	if err != nil {
		return nil, err
	}
	if done != nil {
		defer done(&err)
	}
	c, err := p.Proxy.ListenPacketContext(ctx, m)
	if err != nil || c == nil {
		return c, err
	}
	// Only a packet transport with a known peer can identify a returning
	// datagram. A port alone can collide with another application's socket.
	udp, ok := common.Cast[*net.UDPConn](c)
	if !ok || udp == nil {
		return c, nil
	}
	peer, ok := common.Cast[net.Conn](c)
	if !ok {
		return c, nil
	}
	remote, ok := peer.RemoteAddr().(*net.UDPAddr)
	local, _ := udp.LocalAddr().(*net.UDPAddr)
	if !ok || remote == nil || local == nil {
		return c, nil
	}
	src := local.AddrPort()
	dst := socketEndpoint(remote.AddrPort())
	if src.Addr().IsUnspecified() {
		ip := tunInet4.Addr()
		if dst.Addr().Is6() {
			ip = tunInet6.Addr()
		}
		src = netip.AddrPortFrom(ip, src.Port())
	}
	return callback.NewCloseCallbackPacketConn(c, p.sockets.track(socketFlow{C.UDP, src, dst})), nil
}
