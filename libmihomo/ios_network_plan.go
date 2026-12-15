package libmihomo

import (
	"encoding/json"
	"errors"
	"fmt"
	"net"
	"net/netip"
	"slices"
	"strings"

	"github.com/metacubex/mihomo/common/yaml"
	"github.com/metacubex/mihomo/component/age"
	"github.com/metacubex/mihomo/config"
)

type mobileProfile struct {
	*config.RawConfig `yaml:",inline"`
	RouteMode         string `yaml:"proxycat-ios-route-mode"`
}

// Keep mihomo's defaults and support for encrypted profiles while decoding
// the platform-specific field and the core configuration in one pass.
func decodeMobileProfile(data []byte) (*mobileProfile, error) {
	data, err := age.DecryptBytes(data)
	if err != nil {
		return nil, err
	}
	p := &mobileProfile{RawConfig: config.DefaultRawConfig()}
	if err := yaml.Unmarshal(data, p); err != nil {
		return nil, err
	}
	// Match the TUN listener's supported modes and DNS hijack addresses.
	switch p.Tun.DNSMode {
	case "", "disabled", "native", "hijack":
	default:
		return nil, fmt.Errorf("tun.dns-mode: unsupported mode %q", p.Tun.DNSMode)
	}
	for _, entry := range p.Tun.DNSHijack {
		address := entry
		if _, after, found := strings.Cut(address, "://"); found {
			address = after
		}
		if _, err := netip.ParseAddrPort(strings.Replace(address, "any", "0.0.0.0", 1)); err != nil {
			return nil, fmt.Errorf("tun.dns-hijack: invalid address %q: %w", entry, err)
		}
	}
	if p.GeodataLoader == "standard" {
		p.GeodataLoader = "memconservative"
	}
	return p, nil
}

type ipv4Route struct {
	Address string `json:"address"`
	Mask    string `json:"mask"`
}
type ipv6Route struct {
	Address string `json:"address"`
	Bits    int    `json:"bits"`
}

type iosNetworkPlan struct {
	Scoped    bool        `json:"scoped"`
	IPv4      []ipv4Route `json:"ipv4"`
	IPv6      []ipv6Route `json:"ipv6"`
	HideBadge bool        `json:"hideBadge"`
	loopback  []netip.Addr
}

func (p *mobileProfile) networkPlan(settings RuntimeSettings) (iosNetworkPlan, error) {
	plan := iosNetworkPlan{IPv4: []ipv4Route{}, IPv6: []ipv6Route{}, loopback: slices.Clone(p.Tun.LoopbackAddress)}
	var routes []netip.Prefix
	// Preserve older installations when the profile omits an explicit mode.
	// An explicit route mode always belongs to the profile, even after restore.
	mode := p.RouteMode
	if mode == "" && (settings.EnableLocalDevVPNLoopback || settings.LoopbackOnlyMode) {
		// The old boolean has no stored address. Translate its historical value here.
		addr := netip.MustParseAddr("10.7.0.1")
		routes = []netip.Prefix{netip.PrefixFrom(addr, addr.BitLen())}
		if !slices.Contains(plan.loopback, addr) {
			plan.loopback = append(plan.loopback, addr)
		}
		if settings.LoopbackOnlyMode {
			mode = "profile"
		}
	}
	switch mode {
	case "full", "":
		plan.HideBadge = settings.HideVPNIcon
		// Desktop YAML used to influence gVisor but not install host routes.
		if mode == "full" {
			for _, addr := range plan.loopback {
				routes = append(routes, netip.PrefixFrom(addr, addr.BitLen()))
			}
		}
		routes = append(routes, netip.PrefixFrom(netip.IPv4Unspecified(), 0), netip.PrefixFrom(netip.IPv6Unspecified(), 0))
	case "profile":
		plan.Scoped = true
		if p.RouteMode == "profile" {
			routes = p.Tun.RouteAddress
		}
		if len(routes) == 0 {
			return plan, fmt.Errorf("proxycat-ios-route-mode: profile requires tun.route-address")
		}
		if p.RouteMode == "profile" && hasUnsupportedRoutes(p.Tun) {
			return plan, fmt.Errorf("iOS profile routing supports explicit tun.route-address prefixes only")
		}
	default:
		return plan, fmt.Errorf("unknown proxycat-ios-route-mode %q (expected full or profile)", p.RouteMode)
	}
	for _, prefix := range routes {
		prefix = prefix.Masked()
		addr := prefix.Addr()
		if addr.Is4() {
			mask := net.IP(net.CIDRMask(prefix.Bits(), 32)).String()
			plan.IPv4 = append(plan.IPv4, ipv4Route{addr.String(), mask})
		} else {
			plan.IPv6 = append(plan.IPv6, ipv6Route{addr.String(), prefix.Bits()})
		}
	}
	return plan, nil
}

func hasUnsupportedRoutes(t config.RawTun) bool {
	return len(t.RouteExcludeAddress) > 0 || len(t.RouteAddressSet) > 0 || len(t.RouteExcludeAddressSet) > 0 ||
		len(t.Inet4RouteAddress) > 0 || len(t.Inet6RouteAddress) > 0 ||
		len(t.Inet4RouteExcludeAddress) > 0 || len(t.Inet6RouteExcludeAddress) > 0
}

type preparedSession struct {
	profile      *mobileProfile
	size         int
	initialBytes int64
	settings     RuntimeSettings
	plan         iosNetworkPlan
}

// Accessed under startMu. Release the decoded profile as soon as startup
// consumes it; only the routing plan is needed for the rest of the session.
var errRoutesNeedReconnect = errors.New("reconnect the VPN to apply the profile's tunnel routes")

var pendingSession *preparedSession
var runningSession *iosNetworkPlan

// PrepareIOSNetworkPlan snapshots the selected profile before NE installs
// routes. Start consumes this very same profile even if the host edits it.
// Call Stop if the system fails to install the routes.
func PrepareIOSNetworkPlan() (string, error) {
	startMu.Lock()
	defer startMu.Unlock()
	if started.Load() {
		return "", fmt.Errorf("tunnel is already running")
	}
	if stopDone != nil {
		return "", errMihomoStopping
	}
	pendingSession = nil
	// Profile decoding happens before the extension can call Start.
	startOOMKiller()
	defer func() {
		if pendingSession == nil {
			stopOOMKiller()
		}
	}()
	initialBytes := MemoryUsage()
	settings := refreshRecordingLogLevel()
	data, err := loadActiveYAML(settings)
	if err != nil {
		return "", err
	}
	profile, err := decodeMobileProfile(data)
	if err != nil {
		return "", err
	}
	plan, err := profile.networkPlan(settings)
	if err != nil {
		return "", err
	}
	encoded, err := json.Marshal(plan)
	if err != nil {
		return "", err
	}
	pendingSession = &preparedSession{profile: profile, size: len(data), settings: settings, plan: plan, initialBytes: initialBytes}
	return string(encoded), nil
}

func (p *mobileProfile) checkSessionRoutes(settings RuntimeSettings) error {
	if runningSession == nil {
		return nil
	}
	plan, err := p.networkPlan(settings)
	if err != nil {
		return err
	}
	old := runningSession
	if plan.Scoped != old.Scoped || !slices.Equal(plan.IPv4, old.IPv4) || !slices.Equal(plan.IPv6, old.IPv6) || !slices.Equal(plan.loopback, old.loopback) {
		return errRoutesNeedReconnect
	}
	return nil
}
