package libmihomo

import (
	"net/netip"
	"testing"

	"github.com/metacubex/mihomo/config"
)

func TestApplyIOSLoopbackAddressPreservesConfiguredAddresses(t *testing.T) {
	configured := netip.MustParseAddr("10.7.0.2")
	cfg := &config.Config{General: &config.General{}}
	cfg.General.Tun.LoopbackAddress = []netip.Addr{configured, iosLoopbackAddress}

	applyIOSLoopbackAddress(cfg, true)
	applyIOSLoopbackAddress(cfg, true)

	got := cfg.General.Tun.LoopbackAddress
	if len(got) != 2 || got[0] != configured || got[1] != iosLoopbackAddress {
		t.Fatalf("loopback addresses = %v, want [%s %s] without duplicates", got, configured, iosLoopbackAddress)
	}
}

func TestApplyIOSLoopbackAddressAddsDeviceAddress(t *testing.T) {
	cfg := &config.Config{General: &config.General{}}
	applyIOSLoopbackAddress(cfg, true)

	got := cfg.General.Tun.LoopbackAddress
	if len(got) != 1 || got[0] != netip.MustParseAddr("10.7.0.1") {
		t.Fatalf("loopback addresses = %v, want [10.7.0.1]", got)
	}
}

func TestApplyIOSLoopbackAddressDisabledLeavesProfileUntouched(t *testing.T) {
	configured := netip.MustParseAddr("10.7.0.2")
	cfg := &config.Config{General: &config.General{}}
	cfg.General.Tun.LoopbackAddress = []netip.Addr{configured}

	applyIOSLoopbackAddress(cfg, false)
	if len(cfg.General.Tun.LoopbackAddress) != 1 || cfg.General.Tun.LoopbackAddress[0] != configured {
		t.Fatalf("disabled loopback addresses = %v, want unchanged [%s]", cfg.General.Tun.LoopbackAddress, configured)
	}
}

// Either switch asks for the loopback address: loopback-only mode installs
// only that route and still needs connections to it terminated here.
func TestLoopbackRequested(t *testing.T) {
	cases := []struct {
		name       string
		localDev   bool
		loopbackOn bool
		want       bool
	}{
		{name: "neither switch", want: false},
		{name: "loopback route only", localDev: true, want: true},
		{name: "loopback-only mode", loopbackOn: true, want: true},
		{name: "both switches", localDev: true, loopbackOn: true, want: true},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			settings := RuntimeSettings{
				EnableLocalDevVPNLoopback: tc.localDev,
				LoopbackOnlyMode:          tc.loopbackOn,
			}
			if got := loopbackRequested(settings); got != tc.want {
				t.Fatalf("loopbackRequested() = %v, want %v", got, tc.want)
			}
		})
	}
}
