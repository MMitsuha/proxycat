package libmihomo

import (
	"github.com/metacubex/mihomo/config"
	"testing"
)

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
