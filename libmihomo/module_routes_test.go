package libmihomo

import (
	"encoding/json"
	"slices"
	"strings"
	"testing"

	"github.com/metacubex/mihomo/config"
	C "github.com/metacubex/mihomo/constant"
	"github.com/metacubex/mihomo/rewrite"
)

func TestModuleCatalogRouteLimits(t *testing.T) {
	first := moduleInput{Enabled: true, AllowPolicy: true, Source: "[Rule]\n" +
		strings.Repeat("DOMAIN,one.example.org,REJECT,pre-matching\n", maxModuleRouteRules-1)}
	next := moduleInput{Enabled: true, AllowPolicy: true, Source: "[Rule]\nDOMAIN,two.example.org,DIRECT"}
	check := func(wantLimit bool) {
		t.Helper()
		catalog, err := json.Marshal([]moduleInput{first, next})
		if err != nil {
			t.Fatal(err)
		}
		for _, raw := range []*config.RawConfig{nil, config.DefaultRawConfig()} {
			_, err = decodeModuleCatalog(strings.NewReader(string(catalog)), raw)
			if (err != nil) != wantLimit || IsModuleRouteLimitError(err) != wantLimit {
				t.Fatalf("want route limit %t, got %v", wantLimit, err)
			}
		}
	}
	check(false)
	next.Source += "\nDOMAIN,three.example.org,DIRECT"
	check(true)
	next.AllowPolicy = false
	check(false)
	next.AllowPolicy, next.Enabled = true, false
	check(false)
}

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
		"DOMAIN-WILDCARD,*.co.uk,REJECT", "DOMAIN-KEYWORD,net,REJECT",
		"OR,((DOMAIN,api.example.org),(NETWORK,UDP)),REJECT",
		"AND,((NOT,((DOMAIN,example.org))),(DST-PORT,443)),REJECT",
		"AND,((DOMAIN,example.org),(DST-PORT,0)),REJECT",
		"AND,((DOMAIN,example.org),(UNKNOWN,true)),REJECT",
		"AND,((DOMAIN,example.org),,(NETWORK,TCP)),REJECT",
		"AND,((DOMAIN,example.org),(NETWORK,TCP)broken),REJECT",
		"AND,((DOMAIN,example.org),(NOT,((NETWORK,TCP),(NETWORK,UDP)))),REJECT",
		"AND,((DOMAIN,example.org),(IP-CIDR,0.0.0.0/0)),DIRECT",
		"AND,((DOMAIN,example.org),(NETWORK,TCP)),REJECT,unsupported",
	} {
		if _, err := parseExternalModule(moduleInput{Source: "[Rule]\n" + rule, AllowPolicy: true}); err == nil {
			t.Errorf("unsupported rule accepted: %s", rule)
		}
	}
}

func TestModuleRoutesLogic(t *testing.T) {
	const source = `[Rule]
DOMAIN-SUFFIX,example.org,DIRECT
AND,((OR,((DOMAIN,api.example.org),(DOMAIN,cdn.example.org))),(NETWORK,UDP),(DST-PORT,443),(NOT,((DOMAIN-KEYWORD,cdn)))),REJECT,pre-matching,no-track
AND,((DOMAIN-WILDCARD,*.test.org),(PROTOCOL,QUIC)),REJECT
AND,((DST-PORT,443),(IP-CIDR,192.0.2.1/32,no-resolve)),DIRECT
DOMAIN-KEYWORD,httpdns,REJECT`
	denied, err := parseExternalModule(moduleInput{Source: source})
	if err != nil || len(denied.Routes.rules) != 0 || !denied.Routes.present {
		t.Fatalf("unapproved routing: %+v, %v", denied.Routes, err)
	}
	out, err := parseExternalModule(moduleInput{Source: source, AllowPolicy: true})
	if err != nil {
		t.Fatal(err)
	}
	raw := config.DefaultRawConfig()
	out.Routes.apply(raw)
	if len(raw.Rule) != 5 || !strings.HasPrefix(raw.Rule[0], "AND,") || !strings.Contains(raw.Rule[3], "/32,no-resolve") {
		t.Fatalf("normalized: %v; warnings %v", raw.Rule, out.Warnings)
	}
	cfg, err := config.ParseRawConfig(raw)
	if err != nil {
		t.Fatal(err)
	}
	meta := C.Metadata{Host: "api.example.org", NetWork: C.UDP, DstPort: 443}
	check := func(rule int, want bool) {
		t.Helper()
		if ok, _ := cfg.Rules[rule].Match(&meta, C.RuleMatchHelper{}); ok != want {
			t.Errorf("rule %d: host %s port %d matched %t", rule, meta.Host, meta.DstPort, ok)
		}
	}
	check(0, true)
	meta.DstPort = 8443
	check(0, false)
	meta.DstPort = 443
	meta.Host = "cdn.example.org"
	check(0, false)
	meta.Host = "cdn.test.org"
	check(2, false)
	meta.QUIC = true
	check(2, true)
	meta.NetWork = C.TCP
	check(2, false)
	meta.Host = "other.example.org"
	meta.NetWork = C.UDP
	check(2, false)
}

func TestModuleRouteHTTPConditions(t *testing.T) {
	const source = `[MITM]
hostname=api.example.org
[Rule]
AND,((URL-REGEX,"^https://api.example.org/item/\d{2,4}$"),(USER-AGENT,"App.iOS*")),REJECT,no-track
AND,((URL-REGEX,^https://),(UNSUPPORTED,x)),REJECT`
	_, scopes, err := compileModule(moduleInput{Source: source})
	if err != nil || len(scopes) != 1 || len(scopes[0].Rules) != 1 {
		t.Fatalf("expected exactly one HTTP action, got %v, %v", scopes, err)
	}
	rule := scopes[0].Rules[0]
	expr, err := rewrite.CompileRulePattern(rule.RequestHeaders["User-Agent"])
	if err != nil {
		t.Fatal(err)
	}
	for ua, want := range map[string]bool{"App.iOS/5": true, "AppXiOS": false, "Other": false} {
		if got, err := expr.MatchString(ua); err != nil || got != want {
			t.Errorf("%q matched %t: %v", ua, got, err)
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

func TestModuleProxyRouteNeedsExistingGroup(t *testing.T) {
	out, err := parseExternalModule(moduleInput{Source: "[Rule]\nDOMAIN,example.org,PROXY\nIP-CIDR,192.0.2.1/32,PROXY,no-resolve", AllowPolicy: true})
	if err != nil {
		t.Fatal(err)
	}
	raw := config.DefaultRawConfig()
	raw.Rule = []string{"MATCH,DIRECT"}
	out.Routes.apply(raw)
	if !slices.Equal(raw.Rule, []string{"MATCH,DIRECT"}) {
		t.Fatalf("missing target: %v", raw.Rule)
	}
	raw.ProxyGroup = []map[string]any{{"name": "PROXY", "type": "select", "proxies": []any{"DIRECT"}}}
	out.Routes.apply(raw)
	if len(raw.Rule) != 3 {
		t.Fatalf("existing target: %v", raw.Rule)
	}
	if _, err := config.ParseRawConfig(raw); err != nil {
		t.Fatal(err)
	}
}

func TestModuleCustomExitRequiresExplicitChoice(t *testing.T) {
	const source = `arguments:
  egress: {type: input, default: 'Office'}
rules:
  - 'AND,((DST-PORT,443),(IP-CIDR,192.0.2.1/32,no-resolve)),${args.egress}'
  - 'DOMAIN,example.org,DIRECT'
`
	in := moduleInput{AllowPolicy: true, Source: source}
	for _, choice := range []string{"", "Office", "office", "Office,unknown"} {
		if choice != "" {
			in.Values = map[string]string{"egress": choice}
		}
		out, err := parseExternalModule(in)
		if err != nil {
			t.Fatal(err)
		}
		raw := config.DefaultRawConfig()
		raw.ProxyGroup = []map[string]any{{"name": "Office", "type": "select", "proxies": []any{"DIRECT"}}}
		out.Routes.apply(raw)
		want := []string{"DOMAIN,example.org,DIRECT"}
		if choice == "Office" {
			want = append([]string{"AND,((DST-PORT,443),(IP-CIDR,192.0.2.1/32,no-resolve)),Office"}, want...)
		}
		if !slices.Equal(raw.Rule, want) {
			t.Errorf("choice %q: %v", choice, raw.Rule)
		}
		if _, err := config.ParseRawConfig(raw); err != nil {
			t.Fatal(err)
		}
	}
}

func TestModuleRoutesLimit(t *testing.T) {
	input := moduleInput{Source: "[Rule]\n" + strings.Repeat("DOMAIN,example.org,REJECT\n", maxModuleRouteRules+1), AllowPolicy: true}
	if _, err := parseExternalModule(input); err == nil {
		t.Fatal("expected route count limit")
	}
}
