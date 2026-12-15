package libmihomo

import (
	"testing"

	"github.com/metacubex/mihomo/config"
)

func TestWildcardPortsRespectScopedExclusions(t *testing.T) {
	for _, hosts := range []string{
		"*.example.org:*, -private.example.org:*, -api.example.org:8443, other.test:443, api.example.org:443",
		"-private.example.org:*, other.test:443, api.example.org:443, -api.example.org:8443, *.example.org:*",
	} {
		_, scopes, err := compileModule(moduleInput{Source: "[MITM]\nhostname = " + hosts + "\n[URL Rewrite]\n^https:// - reject"})
		if err != nil {
			t.Fatal(err)
		}
		cfg := new(config.Config)
		if err := cfg.ApplyMitmModules(scopes); err != nil {
			t.Fatal(err)
		}
		for _, tc := range []struct {
			host  string
			port  uint16
			count int
		}{
			{"api.example.org", 443, 1}, {"api.example.org", 8443, 0}, {"api.example.org", 1, 1}, {"api.example.org", 65535, 1},
			{"www.example.org", 8443, 1}, {"private.example.org", 443, 0}, {"private.example.org", 8888, 0},
			{"other.test", 443, 1}, {"other.test", 9443, 0}, {"unrelated.test", 8080, 0}, {"api.example.org", 0, 0},
		} {
			count := 0
			for _, layer := range cfg.Mitm.Layers {
				if layer.ShouldHandle(tc.port) && layer.ShouldHandleDomain(tc.host) {
					count++
				}
			}
			if count != tc.count || count > 0 && !cfg.Mitm.ShouldHandle(tc.port) {
				t.Errorf("%s:%d got %d layers, want %d", tc.host, tc.port, count, tc.count)
			}
		}
	}
}

func TestModuleAllPortBypassNeedsPermission(t *testing.T) {
	in := moduleInput{Source: "http:\n  mitm: ['-private.example.org:*', '-*.private.example.org:*']"}
	out, scopes, err := compileModule(in)
	if err != nil || len(scopes) != 0 || len(out.Warnings) == 0 {
		t.Fatalf("unexpected unapproved bypass: %v %v", scopes, err)
	}
	in.AllowPolicy = true
	_, scopes, err = compileModule(in)
	if err != nil || len(scopes) != 1 {
		t.Fatalf("missing bypass: %v %v", scopes, err)
	}
	cfg := new(config.Config)
	if err := cfg.ApplyMitmModules(scopes); err != nil {
		t.Fatal(err)
	}
	if cfg.Mitm.Enable || cfg.Mitm.ShouldHandle(443) || cfg.Mitm.ShouldHandleDomain("private.example.org") || cfg.Mitm.ShouldHandleDomain("x.private.example.org") {
		t.Fatal("negative list either started interception or failed to exclude host")
	}
}

func TestModulePortAuthorizationKey(t *testing.T) {
	key := func(host string) string {
		input := moduleInput{Source: "[MITM]\nhostname = " + host + "\n[URL Rewrite]\n^https:// - reject"}
		out, scopes, err := compileModule(input)
		if err != nil {
			t.Fatal(err)
		}
		return moduleScopeKey(scopes, input, out)
	}
	fixed := key("api.example.org:443")
	if key("api.example.org") != fixed || key("api.example.org:*") == fixed || key("api.example.org:*, -api.example.org:443") == key("api.example.org:*") {
		t.Fatal("automatic refresh missed a change of host scope")
	}
}

func TestModuleHostLiteralAndLabelWildcards(t *testing.T) {
	cfg := new(config.Config)
	out, scopes, err := compileModule(moduleInput{Source: `[MITM]
hostname = %APPEND% -redirector*.video.example, *.video.example, capis*.taxi.example, www.search.*, 2001:db8:0:0:0:1:0:7, [2001:db8::8]:8443, -[2001:db8::9]:8443
[URL Rewrite]
^https:// - reject`})
	if err != nil || len(out.Warnings) > 0 {
		t.Fatalf("invalid module: %v %v", err, out.Warnings)
	}
	if err := cfg.ApplyMitmModules(scopes); err != nil {
		t.Fatal(err)
	}
	check := func(host string, port uint16, want bool) {
		t.Helper()
		var got bool
		for _, l := range cfg.Mitm.Layers {
			if l.ShouldHandle(port) && l.ShouldHandleDomain(host) {
				got = true
			}
		}
		if got != want {
			t.Errorf("match %q:%d = %v, want %v", host, port, got, want)
		}
	}
	for _, host := range []string{"www.video.example", "streamredirector.video.example", "capis.taxi.example", "CAPIS-2.taxi.example.", "www.search.de", "2001:db8::1:0:7", "2001:db8:0:0:0:1:0:7"} {
		check(host, 443, true)
	}
	for _, host := range []string{"redirector.video.example", "redirector12.video.example", "capis.a.taxi.example", "other.taxi.example", "capis.taxi.example.evil", "www.search.co.jp", "2001:db8::8"} {
		check(host, 443, false)
	}
	check("2001:db8::8", 8443, true)
	check("2001:db8::9", 8443, false)
	check("www.video.example", 8443, false)
}

func TestModuleHostRefusesMalformedOrWideScope(t *testing.T) {
	for _, host := range []string{"example.*", "www.*.*", "api*.org", "*.com", "*.test:0", "[2001:db8::1]:0", "2001:bad::zz", "[fe80::1%en0]:443", "example.org,-*.org"} {
		_, err := parseExternalModule(moduleInput{Source: "[MITM]\nhostname=" + host + "\n[URL Rewrite]\n^https:// - reject"})
		if err == nil {
			t.Errorf("accepted %s", host)
		}
	}
}
