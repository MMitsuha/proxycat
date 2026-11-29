package libmihomo

import (
	"os"
	"path/filepath"
	"testing"
)

func TestBundledProfileYAMLIsValid(t *testing.T) {
	for _, name := range []string{"default-profile.yaml", "sample-profile.yaml"} {
		t.Run(name, func(t *testing.T) {
			path := filepath.Join("..", "BundledAssets", name)
			if name == "sample-profile.yaml" {
				path = filepath.Join("..", name)
			}
			data, err := os.ReadFile(path)
			if err != nil {
				t.Fatalf("read %s: %v", name, err)
			}
			if err := Validate(data); err != nil {
				t.Fatalf("%s is invalid: %v", name, err)
			}
		})
	}
}

func TestPacketTunnelUsesSystemMTUAndBoundedReads(t *testing.T) {
	if err := SetTunFd(7); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = SetTunFd(0) })
	for _, tt := range []struct{ name, yaml string }{
		{"core defaults", "mode: rule\n"},
		{"imported desktop profile", "tun:\n  mtu: 9000\n  recvmsgx: true\n  processors-per-channel: 4\n"},
	} {
		t.Run(tt.name, func(t *testing.T) {
			cfg, err := prepareConfig([]byte(tt.yaml), RuntimeSettings{})
			if err != nil {
				t.Fatal(err)
			}
			tun := cfg.General.Tun
			if tun.MTU != 1500 || tun.RecvMsgX || tun.ProcessorsPerChannel != 1 {
				t.Errorf("fd-mode MTU=%d recvmsgx=%t processors=%d, want 1500/false/1",
					tun.MTU, tun.RecvMsgX, tun.ProcessorsPerChannel)
			}
		})
	}
}

func TestPacketTunnelUsesStreamingGeodataLoader(t *testing.T) {
	cfg, err := prepareConfig([]byte("geodata-loader: standard\ngeodata-mode: true\n"), RuntimeSettings{})
	if err != nil {
		t.Fatal(err)
	}
	if cfg.General.GeodataLoader != "memconservative" || !cfg.General.GeodataMode {
		t.Fatalf("geo config: loader=%q, dat mode=%v", cfg.General.GeodataLoader, cfg.General.GeodataMode)
	}
}

func TestPacketTunnelSkipsUnusedFakeIPAllocations(t *testing.T) {
	t.Setenv("SKIP_SYSTEM_IPV6_CHECK", "true")
	profile := []byte("dns:\n  enhanced-mode: fake-ip\n  fake-ip-range: 198.18.0.1/16\n  fake-ip-range6: fc00::/16\nrules:\n  - MATCH,DIRECT\n")
	cfg, err := prepareConfig(profile, RuntimeSettings{})
	if err != nil {
		t.Fatal(err)
	}
	if cfg.DNS.FakeIPPool != nil || cfg.DNS.FakeIPPool6 != nil || cfg.DNS.FakeIPSkipper != nil {
		t.Fatal("mapping mode retained unused fake-IP pools or filters")
	}
	if !cfg.DNS.FakeIPRange.IsValid() || !cfg.DNS.FakeIPRange6.IsValid() || len(cfg.Rules) != 1 {
		t.Fatal("expected the configured IP ranges and routing rule to be preserved")
	}
}
