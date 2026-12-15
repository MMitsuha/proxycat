package libmihomo

import (
	"encoding/json"
	"errors"
	"net/netip"
	"os"
	"os/exec"
	"path/filepath"
	"runtime/debug"
	"slices"
	"strings"
	"testing"
)

const scopedLoopbackYAML = `proxycat-ios-route-mode: profile
tun:
  route-address: [192.0.2.10/32]
  loopback-address: [192.0.2.10]
`

func TestProfileNetworkPlan(t *testing.T) {
	for _, tc := range []struct {
		name, yaml     string
		legacy, scoped bool
		v4             []ipv4Route
		v6             []ipv6Route
		loopback       []netip.Addr
	}{
		{"desktop routes need opt-in", "tun: {route-address: [10.3.0.0/16]}", false, false, []ipv4Route{{"0.0.0.0", "0.0.0.0"}}, []ipv6Route{{"::", 0}}, nil},
		{"legacy opt-in", "mode: rule", true, false, []ipv4Route{{"10.7.0.1", "255.255.255.255"}, {"0.0.0.0", "0.0.0.0"}}, []ipv6Route{{"::", 0}}, []netip.Addr{netip.MustParseAddr("10.7.0.1")}},
		{"scoped TCP loopback", scopedLoopbackYAML, false, true, []ipv4Route{{"192.0.2.10", "255.255.255.255"}}, nil, []netip.Addr{netip.MustParseAddr("192.0.2.10")}},
		{"explicit full overrides legacy", "proxycat-ios-route-mode: full\ntun: {loopback-address: [10.8.0.2]}", true, false, []ipv4Route{{"10.8.0.2", "255.255.255.255"}, {"0.0.0.0", "0.0.0.0"}}, []ipv6Route{{"::", 0}}, []netip.Addr{netip.MustParseAddr("10.8.0.2")}},
		{"custom routes without loopback", "proxycat-ios-route-mode: profile\ntun: {route-address: [192.0.2.48/24, '2001:db8::1/64']}", true, true, []ipv4Route{{"192.0.2.0", "255.255.255.0"}}, []ipv6Route{{"2001:db8::", 64}}, nil},
	} {
		t.Run(tc.name, func(t *testing.T) {
			p, err := decodeMobileProfile([]byte(tc.yaml))
			if err != nil {
				t.Fatal(err)
			}
			plan, err := p.networkPlan(RuntimeSettings{EnableLocalDevVPNLoopback: tc.legacy, HideVPNIcon: true})
			if err != nil {
				t.Fatal(err)
			}
			if plan.Scoped != tc.scoped || plan.HideBadge == tc.scoped || !slices.Equal(plan.IPv4, tc.v4) || !slices.Equal(plan.IPv6, tc.v6) || !slices.Equal(plan.loopback, tc.loopback) {
				t.Fatalf("unexpected plan: %+v", plan)
			}
		})
	}
}

func TestInvalidScopeRejectedDuringValidation(t *testing.T) {
	for _, s := range []string{"proxycat-ios-route-mode: typo", "proxycat-ios-route-mode: profile", "proxycat-ios-route-mode: profile\ntun: {route-address: [10.0.0.0/8], route-exclude-address: [10.0.1.0/24]}"} {
		if err := Validate([]byte(s)); err == nil {
			t.Errorf("accepted invalid profile: %s", s)
		}
	}
}

func TestSessionScopeChangeRequiresReconnect(t *testing.T) {
	p, err := decodeMobileProfile([]byte(scopedLoopbackYAML))
	if err != nil {
		t.Fatal(err)
	}
	options := RuntimeSettings{}
	plan, err := p.networkPlan(options)
	if err != nil {
		t.Fatal(err)
	}
	runningSession = &plan
	t.Cleanup(func() { runningSession = nil })
	if err := p.checkSessionRoutes(options); err != nil {
		t.Fatal(err)
	}
	p.RouteMode = "full"
	if err := p.checkSessionRoutes(options); err == nil || !strings.Contains(err.Error(), "reconnect") {
		t.Fatalf("scope change = %v", err)
	}
}

func TestPreparedSessionMemoryPolicy(t *testing.T) {
	path := tunnelTestSession(t)
	if path == "" {
		return
	}
	const previous = 512 << 20
	defer debug.SetMemoryLimit(debug.SetMemoryLimit(previous))
	defer Stop()

	for range 2 {
		if _, err := PrepareIOSNetworkPlan(); err != nil {
			t.Fatal(err)
		}
		if killer.Load() == nil || debug.SetMemoryLimit(-1) >= previous {
			t.Fatal("prepared session is not covered by the tunnel memory budget")
		}
	}
	Stop() // NE failed to install the routes before Start.
	checkStopped := func() {
		t.Helper()
		if killer.Load() != nil || pendingSession != nil || debug.SetMemoryLimit(-1) != previous {
			t.Fatal("aborted preparation retained the session or runtime policy")
		}
	}
	checkStopped()
	writeTunnelTestFile(t, path, "[broken")
	if _, err := PrepareIOSNetworkPlan(); err == nil {
		t.Fatal("accepted malformed profile")
	}
	checkStopped()
}

func TestTunnelDNSCacheDefaults(t *testing.T) {
	previous := runningSession
	t.Cleanup(func() { runningSession = previous })
	t.Setenv("SKIP_SYSTEM_IPV6_CHECK", "true")
	for _, tc := range []struct {
		name    string
		session *iosNetworkPlan
		dns     string
		want    int
	}{
		{"desktop", nil, "{}", 0},
		{"iOS default", &iosNetworkPlan{}, "{}", 1024},
		{"iOS smaller", &iosNetworkPlan{}, "{cache-max-size: 64}", 64},
		{"iOS larger", &iosNetworkPlan{}, "{cache-max-size: 8192}", 8192},
	} {
		t.Run(tc.name, func(t *testing.T) {
			runningSession = tc.session
			profile, err := decodeMobileProfile([]byte("dns: " + tc.dns))
			if err != nil {
				t.Fatal(err)
			}
			cfg, err := prepareDecodedConfig(profile.RawConfig, 0, defaultSettings())
			if err != nil {
				t.Fatal(err)
			}
			if got := cfg.DNS.CacheMaxSize; got != tc.want {
				t.Fatalf("cache-max-size = %d, want %d", got, tc.want)
			}
		})
	}
}

func TestPreparedProfileSurvivesSelectionChange(t *testing.T) {
	// Start/Stop installs process-wide listeners. Use the same isolated process
	// fixture as the reload memory test.
	const child = "PROXYCAT_TEST_PREPARED_SESSION"
	dir := os.Getenv(child)
	if dir == "" {
		cmd := exec.Command(os.Args[0], "-test.run=^TestPreparedProfileSurvivesSelectionChange$")
		cmd.Env = append(os.Environ(), child+"="+t.TempDir(), "SKIP_SYSTEM_IPV6_CHECK=true")
		if out, err := cmd.CombinedOutput(); err != nil {
			t.Fatalf("startup: %v\n%s", err, out)
		}
		return
	}
	SetHomeDir(dir)
	SetProfilesDir(dir)
	SetMemoryLimit(256 << 20)
	SetRuntimeSettingsPath(filepath.Join(dir, "settings.json"))
	SetProfileIndexPath(filepath.Join(dir, "index.json"))
	profilePath := filepath.Join(dir, "profile.yaml")
	write := func(path, text string) {
		t.Helper()
		if err := os.WriteFile(path, []byte(text), 0600); err != nil {
			t.Fatal(err)
		}
	}
	write(settingsPath.Load(), `{"activeProfileID":"p","loopbackOnlyMode":true}`)
	write(profileIndexPath.Load(), `[{"id":"p","fileName":"profile.yaml"}]`)
	// Use ordinary YAML with no platform field to exercise the preview preference.
	write(profilePath, "rules: ['MATCH,DIRECT']\n")
	encoded, err := PrepareIOSNetworkPlan()
	if err != nil {
		t.Fatal(err)
	}
	var plan iosNetworkPlan
	if err := json.Unmarshal([]byte(encoded), &plan); err != nil || !plan.Scoped || len(plan.IPv4) != 1 || len(plan.IPv6) != 0 {
		t.Fatalf("preview plan %s: %v", encoded, err)
	}
	write(profilePath, "[broken")
	if err := Start(); err != nil {
		t.Fatalf("Start reread replaced YAML: %v", err)
	}
	defer Stop()
	write(profilePath, "proxycat-ios-route-mode: full\n")
	if err := Reload(); !errors.Is(err, errRoutesNeedReconnect) {
		t.Fatalf("incompatible reload: %v", err)
	}
	if !started.Load() || runningSession == nil || !runningSession.Scoped {
		t.Fatal("incompatible reload discarded active session")
	}
	Stop()
	if pendingSession != nil || runningSession != nil {
		t.Fatal("Stop retained the previous routing plan")
	}
	if _, err := PrepareIOSNetworkPlan(); err != nil || pendingSession.plan.Scoped {
		t.Fatalf("new session: %v", err)
	}
}
