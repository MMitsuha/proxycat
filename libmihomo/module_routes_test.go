package libmihomo

import (
	"slices"
	"strings"
	"testing"

	"github.com/metacubex/mihomo/config"
)

func TestModuleRoutesRequirePermission(t *testing.T) {
	const source = `[Rule]
DOMAIN-SUFFIX,example.org,REJECT
RULE-SET,https://example.org/list,DIRECT
[Host]
home.example.org = 192.0.2.1`
	out, err := parseExternalModule(moduleInput{Source: source})
	if err != nil || len(out.Warnings) == 0 || len(out.FileURLs)+len(out.Routes.hosts)+len(out.Routes.rules) != 0 {
		t.Fatalf("policy-only module must be previewable with a permission warning: %+v, %v", out, err)
	}
}

func TestModuleRoutesRejectBroadPolicies(t *testing.T) {
	for _, rule := range []string{
		"FINAL,DIRECT", "MATCH,REJECT", "DOMAIN-REGEX,.*,REJECT", "DOMAIN-SUFFIX,co.uk,DIRECT",
		"DOMAIN,*.example.org,DIRECT", "DOMAIN,example.org,Custom", "HOST-KEYWORD,com,REJECT",
		"IP-CIDR,0.0.0.0/0,REJECT", "IP-CIDR6,::/0,DIRECT", "RULE-SET,http://example.org/list,REJECT",
		"RULE-SET,https://bad.example/set,Custom", "DOMAIN,example.org,DIRECT,unknown",
	} {
		if _, err := parseExternalModule(moduleInput{Source: "[Rule]\n" + rule, AllowPolicy: true}); err == nil {
			t.Errorf("unsupported rule accepted: %s", rule)
		}
	}
}

func TestModuleRoutesApplyInOrder(t *testing.T) {
	const surge = `[Rule]
DOMAIN-SUFFIX,blocked.example.org,REJECT
IP-CIDR,192.0.2.0/24,DIRECT,no-resolve
[Host]
home.example.org = 192.0.2.1
fixed.example.org = 192.0.2.2
*.example.org = 192.0.2.3
bad.example.org = server:1`
	const qx = `[filter_local]
host,api.example.org,direct
host-suffix,cdn.example.org,reject
ip6-cidr,2001:db8:1::/48,reject,no-resolve`
	raw, err := config.UnmarshalRawConfig([]byte("rules: ['MATCH,DIRECT']\nhosts: {fixed.example.org: 192.0.2.20}"))
	if err != nil {
		t.Fatal(err)
	}
	var routes moduleRoutes
	for _, source := range []string{surge, qx} {
		out, err := parseExternalModule(moduleInput{Source: source, AllowPolicy: true})
		if err != nil {
			t.Fatal(err)
		}
		if err := routes.append(out.Routes); err != nil {
			t.Fatal(err)
		}
	}
	routes.apply(raw)
	want := []string{
		"DOMAIN-SUFFIX,blocked.example.org,REJECT", "IP-CIDR,192.0.2.0/24,DIRECT,no-resolve",
		"DOMAIN,api.example.org,DIRECT", "DOMAIN-SUFFIX,cdn.example.org,REJECT",
		"IP-CIDR6,2001:db8:1::/48,REJECT,no-resolve", "MATCH,DIRECT",
	}
	if !slices.Equal(raw.Rule, want) || len(raw.Hosts) != 2 || raw.Hosts["home.example.org"] != "192.0.2.1" || raw.Hosts["fixed.example.org"] != "192.0.2.20" {
		t.Fatalf("rules %q, hosts %v", raw.Rule, raw.Hosts)
	}
	if _, err := config.ParseRawConfig(raw); err != nil {
		t.Fatal(err)
	}
}

func TestModuleRoutesSetsAreSelectorsOnly(t *testing.T) {
	const rules = "https://example.org/rules"
	const domains = "https://example.org/domains"
	input := moduleInput{
		Source:      "[Rule]\nRULE-SET," + rules + ",REJECT,no-resolve\nDOMAIN-SET," + domains + ",DIRECT",
		AllowPolicy: true,
	}
	preview, err := parseExternalModule(input)
	if err != nil || !slices.Equal(preview.FileURLs, []string{rules, domains}) || len(preview.Routes.rules) != 0 {
		t.Fatalf("preview: %+v %v", preview, err)
	}
	input.Files = map[string][]byte{
		rules:   []byte("# example\nDOMAIN,example.org\nIP-CIDR,192.0.2.0/24\nMATCH,DIRECT\nDOMAIN,excluded.test,DIRECT\nRULE-SET,https://nested.example.org"),
		domains: []byte("cdn.example.org\n.images.example.org\n.com\n*\n"),
	}
	got, err := parseExternalModule(input)
	want := []string{"DOMAIN,example.org,REJECT", "IP-CIDR,192.0.2.0/24,REJECT,no-resolve", "DOMAIN,cdn.example.org,DIRECT", "DOMAIN-SUFFIX,images.example.org,DIRECT"}
	if err != nil || !slices.Equal(got.Routes.rules, want) || !slices.Equal(got.FileURLs, preview.FileURLs) || len(got.Warnings) == 0 {
		t.Fatalf("loaded: %+v %v", got, err)
	}
}

func TestModuleRoutesStash(t *testing.T) {
	input := moduleInput{AllowPolicy: true, Source: `rules:
  - DOMAIN,example.org,DIRECT
hosts:
  test.example.org: '2001:db8::1'
`}
	out, err := parseExternalModule(input)
	if err != nil || len(out.Warnings) != 0 || out.Routes.hosts["test.example.org"] != "2001:db8::1" || !slices.Equal(out.Routes.rules, []string{"DOMAIN,example.org,DIRECT"}) {
		t.Fatalf("stash: %+v %v", out, err)
	}
}

func TestModuleRoutesLimit(t *testing.T) {
	input := moduleInput{Source: "[Rule]\n" + strings.Repeat("DOMAIN,example.org,REJECT\n", maxModuleRouteRules+1), AllowPolicy: true}
	if _, err := parseExternalModule(input); err == nil {
		t.Fatal("expected route count limit")
	}
}
