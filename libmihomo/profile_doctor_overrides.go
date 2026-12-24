package libmihomo

import (
	"slices"
	"strconv"
	"strings"

	"github.com/metacubex/mihomo/config"
	C "github.com/metacubex/mihomo/constant"
	"github.com/metacubex/mihomo/log"
	"go.yaml.in/yaml/v3"
)

// Report only explicit settings that differ. Absent fields get defaults
// during decoding and should not look like edits the user needs to make.
func (d *profileDoctor) checkOverrides(settings RuntimeSettings) {
	field := func(path string) *yaml.Node {
		n := d.root
		for key := range strings.SplitSeq(path, ".") {
			n = sectionValue(n, key)
		}
		return n
	}
	override := func(path string, different bool, replacement string) {
		if n := field(path); different && n != nil {
			d.findings = append(d.findings, doctorFinding{Code: "override", Line: n.Line, Subject: path, Value: replacement})
		}
	}
	level := log.LogLevel(settings.LogLevel)
	override("log-level", d.LogLevel != level, level.String())
	override("dns.enable", !d.DNS.Enable, "true")
	override("dns.enhanced-mode", d.DNS.EnhancedMode != C.DNSMapping, C.DNSMapping.String())
	override("profile.store-selected", !d.Profile.StoreSelected, "true")
	override("profile.store-fake-ip", !d.Profile.StoreFakeIP, "true")
	if loader := field("geodata-loader"); loader != nil && loader.Value == "standard" {
		override("geodata-loader", true, d.GeodataLoader)
	}

	// Apply the same Web UI policy as the tunnel to a private value.
	controller := &config.Controller{}
	applyControllerPolicy(&config.Config{Controller: controller}, settings.DisableExternalController)
	for _, f := range []struct {
		path string
		diff bool
	}{
		{"secret", d.Secret != controller.Secret},
		{"external-controller", d.ExternalController != controller.ExternalController},
		{"external-ui", d.ExternalUI != controller.ExternalUI},
		{"external-controller-unix", d.ExternalControllerUnix != controller.ExternalControllerUnix},
		{"external-controller-tls", settings.DisableExternalController && d.ExternalControllerTLS != ""},
		{"external-controller-pipe", settings.DisableExternalController && d.ExternalControllerPipe != ""},
		{"external-controller-cors.allow-private-network", !settings.DisableExternalController && d.ExternalControllerCors.AllowPrivateNetwork},
		{"external-controller-cors.allow-origins", !settings.DisableExternalController && !slices.Equal(d.ExternalControllerCors.AllowOrigins, controller.Cors.AllowOrigins)},
	} {
		if n := field(f.path); f.diff && n != nil {
			d.add("controller", f.path, n)
		}
	}

	tun := d.Tun
	override("tun.enable", !tun.Enable, "true")
	override("tun.stack", tun.Stack != C.TunGvisor, "gvisor")
	override("tun.mtu", tun.MTU != TunnelMTU, strconv.Itoa(TunnelMTU))
	override("tun.auto-route", tun.AutoRoute, "false")
	override("tun.auto-detect-interface", tun.AutoDetectInterface, "false")
	override("tun.auto-redirect", tun.AutoRedirect, "false")
	override("tun.strict-route", tun.StrictRoute, "false")
	override("tun.recvmsgx", tun.RecvMsgX, "false")
	override("tun.processors-per-channel", tun.ProcessorsPerChannel != 1, "1")
	override("routing-mark", d.RoutingMark != 0, "0")
	for _, path := range []string{"interface-name", "tun.device", "tun.file-descriptor", "tun.inet6-address"} {
		if n := field(path); n != nil && (n.Value != "" || len(n.Content) > 0) {
			d.add("managedTunnel", path, n)
		}
	}

	const mode = "proxycat-ios-route-mode"
	if _, err := d.networkPlan(settings); err != nil {
		d.add("invalidRoutes", mode, field(mode))
	} else if d.RouteMode == "profile" {
		d.add("scopedRoutes", mode, field(mode))
	} else {
		for _, path := range []string{
			"tun.route-address", "tun.route-address-set", "tun.route-exclude-address", "tun.route-exclude-address-set",
			"tun.inet4-route-address", "tun.inet6-route-address", "tun.inet4-route-exclude-address", "tun.inet6-route-exclude-address",
		} {
			if n := field(path); n != nil && len(n.Content) > 0 {
				d.add("ignoredRoute", path, n)
			}
		}
	}
}
