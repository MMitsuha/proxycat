package libmihomo

import (
	"bytes"
	"net/netip"
	"os"
	"path/filepath"
	"testing"

	"github.com/metacubex/mihomo/component/geodata/router"
	"github.com/metacubex/mihomo/config"
	C "github.com/metacubex/mihomo/constant"
	P "github.com/metacubex/mihomo/constant/provider"
	"github.com/metacubex/mihomo/rules/provider"
	"google.golang.org/protobuf/proto"
)

func ruleDataHome(t *testing.T, home string) {
	t.Helper()
	old := C.Path.HomeDir()
	C.SetHomeDir(home)
	t.Cleanup(func() { C.SetHomeDir(old) })
}

func assertDataRule(t *testing.T, d *ruleTestData, m C.Metadata, kind, key string, want bool, reason string, args ...string) {
	t.Helper()
	got, why := d.check(kind, key, args)(&m)
	if got != want || why != reason {
		t.Errorf("%s,%s %v: got (%t,%q), want (%t,%q)", kind, key, args, got, why, want, reason)
	}
}

func TestRuleTestDataBundled(t *testing.T) {
	home := "../BundledAssets/geo"
	if _, err := os.Stat(filepath.Join(home, "geosite.dat")); os.IsNotExist(err) {
		t.Skip("bundled assets not installed")
	}
	ruleDataHome(t, home)
	raw := &config.RawConfig{}
	d := newRuleTestData(raw, "")
	defer d.close()
	m := C.Metadata{Host: "WWW.Google.com", DstIP: netip.MustParseAddr("8.8.8.8"), SrcIP: netip.MustParseAddr("223.5.5.5")}
	assertDataRule(t, d, m, "GEOSITE", "google", true, "")
	assertDataRule(t, d, m, "GEOSITE", "!google", false, "")
	assertDataRule(t, d, m, "IP-ASN", "15169", true, "")
	assertDataRule(t, d, m, "SRC-IP-ASN", "15169", false, "")
	for _, mode := range []bool{false, true} {
		raw.GeodataMode = mode
		assertDataRule(t, d, m, "GEOIP", "CN", false, "")
		assertDataRule(t, d, m, "SRC-GEOIP", "CN", true, "")
		assertDataRule(t, d, m, "GEOIP", "cn", true, "", "src")
	}
}

func TestRuleTestDataLocal(t *testing.T) {
	home := t.TempDir()
	ruleDataHome(t, home)
	write := func(file string, p proto.Message) {
		data, err := proto.Marshal(p)
		if err != nil {
			t.Fatal(err)
		}
		if err = os.WriteFile(filepath.Join(home, file), data, 0600); err != nil {
			t.Fatal(err)
		}
	}
	write("GeoSite.dat", &router.GeoSiteList{Entry: []*router.GeoSite{{CountryCode: "TEST", Domain: []*router.Domain{
		{Type: router.Domain_Domain, Value: "abc.test", Attribute: []*router.Domain_Attribute{{Key: "cn"}}},
		{Type: router.Domain_Full, Value: "other.test"},
	}}}})
	write("GeoIP.dat", &router.GeoIPList{Entry: []*router.GeoIP{{CountryCode: "TEST", Cidr: []*router.CIDR{{Ip: []byte{192, 0, 2, 0}, Prefix: 24}}}}})
	raw := &config.RawConfig{}
	raw.GeodataMode = true
	raw.RuleProvider = map[string]map[string]any{"nested": {"type": "inline", "behavior": "classical", "payload": []string{"AND,((GEOSITE,test@cn),(GEOIP,test))"}}}
	d := newRuleTestData(raw, "")
	defer d.close()
	m := C.Metadata{Host: "www.abc.test"}
	assertDataRule(t, d, m, "GEOSITE", "test@CN", true, "")
	assertDataRule(t, d, m, "GEOSITE", "test@other", false, "")
	assertDataRule(t, d, m, "GEOSITE", "!unknown", false, "geo")
	assertDataRule(t, d, m, "GEOIP", "test", false, "dns")
	assertDataRule(t, d, m, "IP-ASN", "123", false, "address", "no-resolve")
	assertDataRule(t, d, m, "SRC-GEOIP", "test", false, "context")
	m.DstIP = netip.MustParseAddr("192.0.2.1")
	assertDataRule(t, d, m, "GEOIP", "test", true, "")
	assertDataRule(t, d, m, "RULE-SET", "nested", true, "")
	assertDataRule(t, d, m, "GEOIP", "!test", false, "")
	assertDataRule(t, d, m, "IP-ASN", "123", false, "geo")
}

func TestRuleTestDataProviders(t *testing.T) {
	home := t.TempDir()
	ruleDataHome(t, home)
	raw, err := decodeMobileProfile([]byte(`rule-providers:
  scoped: {type: http, behavior: domain, url: https://example.invalid/1, path: ./same.yaml}
  byHeader: {type: http, behavior: domain, url: https://example.invalid/2, header: {X-Profile: [one]}}
  byURL: {type: http, behavior: domain, format: text, url: https://example.invalid/2}
  inline: {type: inline, behavior: classical, payload: ['IP-CIDR,192.0.2.0/24','DOMAIN,abc.test']}
  ips: {type: file, behavior: ipcidr, path: ./ips.mrs, format: mrs}
  sites: {type: file, behavior: domain, path: sites.mrs, format: mrs}
  broken: {type: file, behavior: domain, path: broken.mrs, format: mrs}
  outside: {type: file, behavior: domain, path: ../outside.yaml}
  escape: {type: file, behavior: domain, path: escape.yaml}
  fallback: {type: http, behavior: domain, url: https://example.invalid/missing, payload: ['+.abc.test']}
`))
	if err != nil {
		t.Fatal(err)
	}
	write := func(path string, data []byte) {
		if err := os.MkdirAll(filepath.Dir(path), 0700); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(path, data, 0600); err != nil {
			t.Fatal(err)
		}
	}
	isolated := &config.RawConfig{RuleProvider: map[string]map[string]any{"scoped": {"type": "http", "url": "https://example.invalid/1", "path": "./same.yaml"}}}
	scopeProviderCaches(isolated, "first")
	path := isolated.RuleProvider["scoped"]["path"].(string)
	write(filepath.Join(home, path), []byte("payload:\n  - '+.abc.test'\n"))
	write(filepath.Join(home, "same.yaml"), []byte("payload: ['+.abc.test']"))
	write(C.Path.GetPathByHash("rules", "https://example.invalid/2"), []byte("# comment\n// comment\n+.abc.test"))
	for _, item := range []struct {
		file, line string
		behavior   P.RuleBehavior
	}{{"ips.mrs", "192.0.2.0/24", P.IPCIDR}, {"sites.mrs", "+.abc.test", P.Domain}} {
		var buf bytes.Buffer
		if err := provider.ConvertToMrs([]byte(item.line), item.behavior, P.TextRule, &buf); err != nil {
			t.Fatal(err)
		}
		write(filepath.Join(home, item.file), buf.Bytes())
	}
	write(filepath.Join(home, "broken.mrs"), []byte("bad data"))
	outside := filepath.Join(t.TempDir(), "outside.yaml")
	write(outside, []byte("payload: ['+.abc.test']"))
	if err := os.Symlink(outside, filepath.Join(home, "escape.yaml")); err != nil {
		t.Fatal(err)
	}
	d := newRuleTestData(raw.RawConfig, "first")
	defer d.close()
	m := C.Metadata{Host: "abc.test", SrcIP: netip.MustParseAddr("192.0.2.2")}
	for _, name := range []string{"scoped", "byURL", "inline", "sites", "fallback"} {
		assertDataRule(t, d, m, "RULE-SET", name, true, "")
	}
	for _, name := range []string{"escape", "outside", "broken", "missing", "byHeader"} {
		assertDataRule(t, d, m, "RULE-SET", name, false, "provider")
	}
	assertDataRule(t, d, m, "RULE-SET", "ips", true, "", "src")
	assertDataRule(t, d, C.Metadata{}, "RULE-SET", "ips", false, "context", "src")
	assertDataRule(t, d, m, "RULE-SET", "ips", false, "dns")
	assertDataRule(t, d, m, "RULE-SET", "ips", false, "address", "no-resolve")
	m.Host = "other.test"
	assertDataRule(t, d, m, "RULE-SET", "inline", false, "dns")
	other := newRuleTestData(raw.RawConfig, "second")
	defer other.close()
	m.Host = "abc.test"
	assertDataRule(t, other, m, "RULE-SET", "scoped", false, "provider")
	if raw.RuleProvider["scoped"]["path"] != "./same.yaml" {
		t.Fatal("profile mutated")
	}
}

func TestRuleTestDataLargeYAML(t *testing.T) {
	const items = 20000
	var data bytes.Buffer
	data.WriteString("# provider\nrules:\n")
	for range items {
		data.WriteString("  - '+.abc.test' # rule\n")
	}
	count := 0
	if !readRuleTestYAML(data.Bytes(), func(line string) {
		if line != "+.abc.test" {
			t.Fatal(line)
		}
		count++
	}) || count != items {
		t.Fatalf("decoded %d of %d entries", count, items)
	}
}

func TestRuleTestDataClassicalLogical(t *testing.T) {
	ruleDataHome(t, t.TempDir())
	raw, err := decodeMobileProfile([]byte(`rule-providers:
  local:
    type: inline
    behavior: classical
    payload:
      - AND,((GEOIP,LAN),(DOMAIN,example.test))
      - NOT,((GEOSITE,not-installed))
`))
	if err != nil {
		t.Fatal(err)
	}
	d := newRuleTestData(raw.RawConfig, "")
	defer d.close()
	m := C.Metadata{Host: "example.test", DstIP: netip.MustParseAddr("192.168.1.1")}
	assertDataRule(t, d, m, "RULE-SET", "local", true, "")
	m.Host = "other.test"
	assertDataRule(t, d, m, "RULE-SET", "local", false, "geo")
}
