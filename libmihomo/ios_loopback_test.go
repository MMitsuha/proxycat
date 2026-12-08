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
