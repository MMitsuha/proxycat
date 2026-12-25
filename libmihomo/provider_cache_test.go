package libmihomo

import (
	"fmt"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"sync/atomic"
	"testing"
	"time"

	C "github.com/metacubex/mihomo/constant"
	P "github.com/metacubex/mihomo/constant/provider"
	"github.com/metacubex/mihomo/tunnel"
)

func TestProfileSwitchIsolatesProxyAndRuleDownloads(t *testing.T) {
	first := tunnelTestSession(t)
	if first == "" {
		return
	}
	var downloads atomic.Int32
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		downloads.Add(1)
		source := filepath.Base(r.URL.Path)
		switch filepath.Dir(r.URL.Path) {
		case "/nodes":
			fmt.Fprintf(w, "proxies: [{name: node-%s, type: direct}]\n", source)
		case "/domains":
			fmt.Fprintf(w, "payload:\n  - %s.example\n", source)
		default:
			http.NotFound(w, r)
		}
	}))
	defer server.Close()
	profile := func(source string) string {
		return fmt.Sprintf(`proxy-providers:
  p1: {type: http, url: "%[1]s/nodes/%[2]s", path: ./providers/p1.yaml, interval: 3600}
proxy-groups:
  - {name: Choice, type: select, use: [p1]}
rule-providers:
  sites: {type: http, behavior: domain, url: "%[1]s/domains/%[2]s", PATH: ./rules/sites.yaml, interval: 3600}
rules: ['RULE-SET,sites,Choice', 'MATCH,DIRECT']
`, server.URL, source)
	}
	check := func(want string) {
		t.Helper()
		nodes := tunnel.Providers()["p1"].Proxies()
		if len(nodes) != 1 {
			t.Errorf("got %d nodes, want 1", len(nodes))
		} else if got := nodes[0].Name(); got != "node-"+want {
			t.Errorf("provider returned %s, want node-%s", got, want)
		}
		for _, source := range []string{"a", "b", "c"} {
			host := source + ".example"
			match, _ := tunnel.Rules()[0].Match(&C.Metadata{Host: host}, C.RuleMatchHelper{})
			if match != (source == want) {
				t.Errorf("source %s: rule matched %s = %t", want, host, match)
			}
		}
	}
	waitRuleProvider := func() {
		t.Helper()
		deadline := time.Now().Add(2 * time.Second)
		for time.Now().Before(deadline) {
			if rp := tunnel.RuleProviders()["sites"]; rp != nil && rp.Count() > 0 {
				return
			}
			time.Sleep(5 * time.Millisecond)
		}
		t.Fatalf("timed out waiting for deferred rule provider sites to load")
	}
	second := filepath.Join(filepath.Dir(first), "second.yaml")
	writeTunnelTestFile(t, profileIndexPath.Load(), `[{"id":"p","fileName":"profile.yaml"},{"id":"q","fileName":"second.yaml"}]`)
	writeTunnelTestFile(t, first, profile("a"))
	writeTunnelTestFile(t, second, profile("b"))
	if err := Start(); err != nil {
		t.Fatal(err)
	}
	defer Stop()
	waitRuleProvider()
	check("a")
	reload := func(id string) {
		t.Helper()
		writeTunnelTestFile(t, settingsPath.Load(), fmt.Sprintf(`{"activeProfileID":%q,"disableExternalController":true}`, id))
		if err := Reload(); err != nil {
			t.Fatal(err)
		}
	}
	reload("q")
	waitRuleProvider()
	check("b")
	// Editing the URL in place must also retire the previous source's cache.
	writeTunnelTestFile(t, second, profile("c"))
	reload("q")
	waitRuleProvider()
	check("c")
	// Switching back to the already-cached profile must load synchronously with no new download.
	reload("p")
	check("a")
	if n := downloads.Load(); n != 6 {
		t.Errorf("got %d downloads, want one per source and provider, including reuse on the return switch", n)
	}
}

func TestProviderCacheIdentityAndLocalPaths(t *testing.T) {
	dir := t.TempDir()
	old := C.Path.HomeDir()
	C.SetHomeDir(dir)
	t.Cleanup(func() { C.SetHomeDir(old) })
	const url = "https://example.invalid/feed"
	path := func(id, fields string) string {
		t.Helper()
		data := []byte("proxy-providers:\n  sub: {" + fields + "}\n")
		profile, err := decodeMobileProfile(data)
		if err != nil {
			t.Fatal(err)
		}
		cfg, err := parseReloadCandidate(profile.RawConfig, len(data), id)
		if err != nil {
			t.Fatal(err)
		}
		return cfg.Providers["sub"].(interface{ Vehicle() P.Vehicle }).Vehicle().Path()
	}
	const remote = "type: http, url: " + url
	const named = remote + ", path: ./nodes.yaml"
	a := path("a", named)
	if a == path("b", named) || a != path("a", named) {
		t.Error("explicit cache must be stable within a profile and separate across profiles")
	}
	if path("a", remote+", header: {X-Feed: [one]}") == path("a", remote+", header: {X-Feed: [two]}") {
		t.Error("different HTTP headers reused the same subscription")
	}
	if got := path("a", remote); got != C.Path.GetPathByHash("proxies", url) {
		t.Errorf("lost existing URL-based cache: %s", got)
	}
	if got := path("a", "type: file, path: ./nodes.yaml"); got != filepath.Join(dir, "nodes.yaml") || got == a {
		t.Errorf("local file moved or shared with a remote download: %s", got)
	}
	bad := []byte("proxy-providers:\n  sub: {" + remote + ", path: ../outside.yaml}\n")
	profile, err := decodeMobileProfile(bad)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := parseReloadCandidate(profile.RawConfig, len(bad), "a"); err == nil {
		t.Error("accepted unsafe provider path")
	}
}
