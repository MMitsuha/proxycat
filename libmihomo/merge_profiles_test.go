package libmihomo

import (
	"encoding/json"
	"slices"
	"strconv"
	"strings"
	"testing"

	"github.com/metacubex/mihomo/config"
	C "github.com/metacubex/mihomo/constant"
	"go.yaml.in/yaml/v3"
)

const mergeProfileA = `# profile A settings
mixed-port: 7890
proxies:
  - name: Alpha # first node
    type: ss
    server: a.example
    port: 8388
    cipher: aes-256-gcm
    password: "alpha-pass"
  - name: Shared
    type: ss
    server: first.example
    port: 8388
    cipher: aes-256-gcm
    password: "shared-first"
proxy-groups:
  - name: Select
    type: select
    proxies: [Alpha, Shared, DIRECT]
proxy-providers:
  sub-a:
    type: http
    url: https://a.example/sub.yaml
    interval: 86400
rules:
  - GEOIP,CN,DIRECT
  - MATCH,Select
mitm:
  enable: true
  domain:
    - a.example
  ports:
    - 443
    - 80
  rules:
    - url: "https://a.example/rewrite.js"
      action: reject
`

const mergeProfileB = `# profile B settings
proxies:
  # beta node
  - name: Beta
    type: vmess
    server: b.example
    port: 443
    uuid: b-uuid
    alterId: 0
    cipher: auto
  - name: Shared
    type: ss
    server: second.example
    port: 8388
    cipher: aes-256-gcm
    password: "shared-second"
proxy-groups:
  - name: Select
    type: select
    proxies: [Beta, Shared, DIRECT]
  - name: Auto
    type: url-test
    proxies: [Alpha, Beta]
    url: http://www.gstatic.com/generate_204
    interval: 300
proxy-providers:
  sub-a:
    type: http
    url: https://conflict.example/sub.yaml
  sub-b:
    type: http
    url: https://b.example/sub.yaml
rules:
  - GEOIP,CN,DIRECT
  - DOMAIN-SUFFIX,example.com,Beta
  - MATCH,Select
mitm:
  enable: true
  domain:
    - a.example
  ports:
    - 80
    - 443
  rules:
    - url: "https://b.example/rewrite.js"
      action: reject
`

func mergeProfiles(t *testing.T, sources ...string) string {
	t.Helper()
	input, err := json.Marshal(sources)
	if err != nil {
		t.Fatal(err)
	}
	out, err := MergeProfiles(input)
	if err != nil {
		t.Fatal(err)
	}
	return string(out)
}

func mergedRoot(t *testing.T, merged string) map[string]any {
	t.Helper()
	var root map[string]any
	if err := yaml.Unmarshal([]byte(merged), &root); err != nil {
		t.Fatalf("merged output does not parse: %v\n%s", err, merged)
	}
	return root
}

func stringList(t *testing.T, value any) []string {
	t.Helper()
	items, ok := value.([]any)
	if !ok {
		t.Fatalf("expected a list, got %#v", value)
	}
	var out []string
	for _, item := range items {
		switch v := item.(type) {
		case string:
			out = append(out, v)
		case int:
			out = append(out, strconv.Itoa(v))
		default:
			t.Fatalf("expected plain list entries, got %#v", item)
		}
	}
	return out
}

func mappingNames(t *testing.T, value any) []string {
	t.Helper()
	items, ok := value.([]any)
	if !ok {
		t.Fatalf("expected a list, got %#v", value)
	}
	var names []string
	for _, item := range items {
		entry, ok := item.(map[string]any)
		if !ok {
			t.Fatalf("expected a mapping entry, got %#v", item)
		}
		name, ok := entry["name"].(string)
		if !ok {
			t.Fatalf("expected a named entry, got %#v", entry)
		}
		names = append(names, name)
	}
	return names
}

func TestMergeProfilesCombinesEverything(t *testing.T) {
	merged := mergeProfiles(t, mergeProfileA, mergeProfileB)
	root := mergedRoot(t, merged)

	// Settings the merge does not combine come from the first profile.
	if root["mixed-port"] != 7890 {
		t.Errorf("mixed-port = %#v, want the first profile's 7890", root["mixed-port"])
	}
	if !strings.Contains(merged, "# profile A settings") {
		t.Error("the base profile's head comment was dropped")
	}
	if !strings.Contains(merged, "# first node") {
		t.Error("an untouched proxy entry lost its comment")
	}
	if !strings.Contains(merged, "# beta node") {
		t.Error("a moved proxy entry lost its comment")
	}

	proxies := root["proxies"]
	if names := mappingNames(t, proxies); !slices.Equal(names, []string{"Alpha", "Shared", "Beta"}) {
		t.Errorf("proxy names = %v, want [Alpha Shared Beta]", names)
	}
	// The duplicate keeps the first occurrence.
	for _, entry := range proxies.([]any) {
		mapping := entry.(map[string]any)
		if mapping["name"] == "Shared" && mapping["server"] != "first.example" {
			t.Errorf("Shared server = %v, want first.example", mapping["server"])
		}
	}

	groups := root["proxy-groups"]
	if names := mappingNames(t, groups); !slices.Equal(names, []string{"Select", "Auto"}) {
		t.Fatalf("group names = %v, want [Select Auto]", names)
	}
	for _, entry := range groups.([]any) {
		mapping := entry.(map[string]any)
		if mapping["name"] != "Select" {
			continue
		}
		members := stringList(t, mapping["proxies"])
		if !slices.Equal(members, []string{"Alpha", "Shared", "DIRECT", "Beta"}) {
			t.Errorf("Select members = %v, want [Alpha Shared DIRECT Beta]", members)
		}
	}

	providers, ok := root["proxy-providers"].(map[string]any)
	if !ok || len(providers) != 2 {
		t.Fatalf("providers = %#v, want two entries", root["proxy-providers"])
	}
	subA := providers["sub-a"].(map[string]any)
	if subA["url"] != "https://a.example/sub.yaml" {
		t.Errorf("sub-a url = %v, want the first profile's", subA["url"])
	}
	if _, ok := providers["sub-b"]; !ok {
		t.Error("sub-b is missing")
	}

	rules := stringList(t, root["rules"])
	wantRules := []string{"GEOIP,CN,DIRECT", "DOMAIN-SUFFIX,example.com,Beta", "MATCH,Select"}
	if !slices.Equal(rules, wantRules) {
		t.Errorf("rules = %v, want %v", rules, wantRules)
	}

	mitm, ok := root["mitm"].(map[string]any)
	if !ok {
		t.Fatalf("merged output has no mitm block:\n%s", merged)
	}
	if enabled, ok := mitm["enable"].(bool); !ok || !enabled {
		t.Errorf("mitm.enable = %#v, want true (any profile enabling wins)", mitm["enable"])
	}
	if domain := stringList(t, mitm["domain"]); !slices.Equal(domain, []string{"a.example"}) {
		t.Errorf("mitm.domain = %v, want [a.example]", domain)
	}
	if ports := stringList(t, mitm["ports"]); !slices.Equal(ports, []string{"443", "80"}) {
		t.Errorf("mitm.ports = %v, want [443 80]", ports)
	}
	ruleList, ok := mitm["rules"].([]any)
	if !ok || len(ruleList) != 2 {
		t.Fatalf("mitm.rules = %#v, want both distinct rules", mitm["rules"])
	}
}

func TestMergeProfilesKeepsRulesWithinOriginalScope(t *testing.T) {
	const rule = "rules: [{url: '.*', action: reject}]"
	const a = "mitm: {enable: true, domain: [a.example], ports: [443], " + rule + "}"
	const noPorts = "mitm: {enable: true, domain: [a.example], " + rule + "}"
	for _, pair := range [][2]string{
		{a, "mitm: {enable: true, domain: [b.example], ports: [443]}"},
		{a, "mitm: {enable: true, ports: [443]}"},
		{a, "mitm: {enable: true, domain: [a.example], ports: [80]}"},
		{noPorts, a},
	} {
		for _, sources := range [][]string{{pair[0], pair[1]}, {pair[1], pair[0]}} {
			data, _ := json.Marshal(sources)
			if out, err := MergeProfiles(data); err == nil || !strings.Contains(err.Error(), "mitm.rules") {
				t.Fatalf("expected rule scope refusal for %v, got %s, %v", sources, out, err)
			}
		}
	}
	wide := "mitm: {enable: true, domain: [b.example, a.example], ports: [443], " + rule + "}"
	mergeProfiles(t, wide, "mitm: {enable: true, domain: [a.example], ports: [443]}")
	mergeProfiles(t, wide, strings.Replace(a, "action: reject", "action: reject, enabled: false", 1))
}

func TestMergeProfilesPreservesNamedJobs(t *testing.T) {
	const a = "mitm: {enable: true, jobs: [{name: alpha, script: 'function run() { return 1 }'}]}"
	const b = "mitm: {enable: true, jobs: [{name: beta, script: 'function run() { return 2 }'}, {name: ' alpha ', script: 'function run() { return 3 }'}]}"
	merged := mergeProfiles(t, a, b)
	if err := Validate([]byte(merged)); err != nil {
		t.Fatal(err)
	}
	jobs := mergedRoot(t, merged)["mitm"].(map[string]any)["jobs"]
	if !slices.Equal(mappingNames(t, jobs), []string{"alpha", "beta"}) || !strings.Contains(merged, "return 1") || strings.Contains(merged, "return 3") {
		t.Fatalf("incorrect jobs: %s", merged)
	}
}

func TestMergeProfilesDeduplicatesIdenticalMITMRules(t *testing.T) {
	a := "mitm:\n  enable: true\n  rules:\n    - url: \"https://same.example/r.js\"\n      action: reject\n"
	b := "mitm:\n  enable: true\n  rules:\n    - url: \"https://same.example/r.js\"\n      action: reject\n"
	merged := mergeProfiles(t, a, b)
	root := mergedRoot(t, merged)
	rules := root["mitm"].(map[string]any)["rules"].([]any)
	if len(rules) != 1 {
		t.Errorf("mitm.rules = %#v, want the identical rule merged once", rules)
	}
}

func TestMergeProfilesEnablesMITMWhenOnlyLaterProfileDoes(t *testing.T) {
	a := "proxies:\n  - {name: A, type: ss, server: a, port: 1, cipher: aes-256-gcm, password: x}\n"
	b := "mitm:\n  enable: true\n  domain: [b.example]\n"
	merged := mergeProfiles(t, a, b)
	root := mergedRoot(t, merged)
	mitm, ok := root["mitm"].(map[string]any)
	if !ok {
		t.Fatalf("merged output has no mitm block:\n%s", merged)
	}
	if enabled, _ := mitm["enable"].(bool); !enabled {
		t.Error("mitm.enable should be true")
	}
	if domain := stringList(t, mitm["domain"]); !slices.Equal(domain, []string{"b.example"}) {
		t.Errorf("mitm.domain = %v", domain)
	}
}

func TestMergeProfilesKeepsFirstMITMDomainsWhenLaterDisables(t *testing.T) {
	a := "mitm: {enable: true, domain: [a.example], ports: [443]}"
	b := "mitm: {enable: false, domain: [b.example], ports: [8443], encrypted-sni-policy: reject, exclude-domain: [a.example], auto-quic-fallback: true}"
	for _, pair := range [][]string{{a, b}, {b, a}} {
		merged := mergeProfiles(t, pair...)
		raw, err := config.UnmarshalRawConfig([]byte(merged))
		if err != nil {
			t.Fatal(err)
		}
		if !raw.Mitm.Enable || raw.Mitm.AutoQUICFallback || len(raw.Mitm.ExcludeDomain) != 0 || !slices.Equal(raw.Mitm.Domain, []string{"a.example"}) ||
			len(raw.Mitm.Ports) != 1 || raw.Mitm.Ports[0] != 443 || raw.Mitm.EncryptedSNIPolicy.String() != "skip" {
			t.Fatalf("unexpected combined MITM scope:\n%s", merged)
		}
	}
}

func TestMergeProfilesPreservesMITMExclusionsAndFallback(t *testing.T) {
	const https = "mitm: {enable: true, domain: [+.example], exclude-domain: [private.example], ports: [443], auto-quic-fallback: true}"
	const http = "mitm: {enable: true, domain: [+.example], exclude-domain: [private.example], ports: [80], auto-quic-fallback: false}"
	for _, pair := range [][]string{{http, https}, {https, http}} {
		merged := mergeProfiles(t, pair...)
		raw, err := config.UnmarshalRawConfig([]byte(merged))
		if err != nil {
			t.Fatal(err)
		}
		if !raw.Mitm.AutoQUICFallback || !slices.Equal(raw.Mitm.ExcludeDomain, []string{"private.example"}) {
			t.Fatalf("unexpected combined MITM fallback or exclusions:\n%s", merged)
		}
	}
}

func TestMergeProfilesPreservesMITMScope(t *testing.T) {
	const a443 = "mitm: {enable: true, domain: [a.example], ports: [443]}"
	const b8443 = "mitm: {enable: true, domain: [b.example], ports: [8443]}"
	const all443 = "mitm: {enable: true, domain: [], ports: [443]}"
	const a8443 = "mitm: {enable: true, domain: [a.example], ports: [8443]}"
	const b443 = "mitm: {enable: true, domain: [b.example], ports: [443]}"
	const noPorts = "mitm: {enable: true, domain: [b.example]}"
	const disabledPorts = "mitm: {enable: false, domain: [b.example], ports: [8443]}"
	const rejectECH = "mitm: {enable: true, domain: [a.example], ports: [8443], encrypted-sni-policy: reject}"
	const providerA = "rule-providers: {sites: {type: inline, behavior: domain, payload: [a.example]}}\nmitm: {enable: true, domain: ['rule-set:sites'], ports: [443]}"
	const providerB = "rule-providers: {sites: {type: inline, behavior: domain, payload: [b.example]}}\nmitm: {enable: true, domain: ['rule-set:sites'], ports: [443]}"
	const exclude = "mitm: {enable: true, domain: [+.example], exclude-domain: [other.example], ports: [443]}"
	const auto = "mitm: {enable: true, domain: [a.example], ports: [443], auto-quic-fallback: true}"
	const noFilter = "mitm: {enable: true, ports: [443], auto-quic-fallback: true}"
	for _, tc := range []struct {
		name    string
		sources []string
		want    map[string]bool
	}{
		{"different domains and ports", []string{a443, b8443}, nil},
		{"all domains on one port only", []string{all443, a8443}, nil},
		{"different encrypted SNI policies per port", []string{a443, rejectECH}, nil},
		{"different definitions of a MITM rule provider", []string{providerA, providerB}, nil},
		{"different definitions of an exclusion provider", []string{strings.Replace(providerA, "domain:", "exclude-domain:", 1), strings.Replace(providerB, "domain:", "exclude-domain:", 1)}, nil},
		{"different exclusions", []string{exclude, a443}, nil},
		{"different fallback preferences", []string{auto, b443}, nil},
		{"fallback scope lost to a port-only profile", []string{auto, noFilter}, nil},
		{"matching domains", []string{a443, a8443}, map[string]bool{"a.example:443": true, "a.example:8443": true}},
		{"matching ports", []string{a443, b443}, map[string]bool{"a.example:443": true, "b.example:443": true}},
		{"all domains on a shared port", []string{all443, a443}, map[string]bool{"a.example:443": true, "b.example:443": true, "other.example:443": true}},
		{"complete rectangle", []string{a443, b8443, a8443, b443}, map[string]bool{"a.example:443": true, "b.example:443": true, "a.example:8443": true, "b.example:8443": true}},
		{"enabled with no ports", []string{noPorts, a443}, map[string]bool{"a.example:443": true}},
		{"enabled no ports and disabled with ports", []string{noPorts, disabledPorts}, map[string]bool{}},
	} {
		t.Run(tc.name, func(t *testing.T) {
			sources := append([]string(nil), tc.sources...)
			for attempt := 0; attempt < 2; attempt++ {
				if attempt == 1 {
					slices.Reverse(sources)
				}
				input, err := json.Marshal(sources)
				if err != nil {
					t.Fatal(err)
				}
				merged, err := MergeProfiles(input)
				if tc.want == nil {
					if err == nil || !strings.Contains(err.Error(), "MITM interception scope") {
						t.Fatalf("expected incompatible scope error, got %v\n%s", err, merged)
					}
					continue
				}
				if err != nil {
					t.Fatal(err)
				}
				raw, err := config.UnmarshalRawConfig(merged)
				if err != nil {
					t.Fatal(err)
				}
				parsed, err := config.ParseRawConfig(raw)
				if err != nil {
					t.Fatal(err)
				}
				for _, domain := range []string{"a.example", "b.example", "other.example"} {
					for _, port := range []uint16{443, 8443} {
						address := domain + ":" + strconv.Itoa(int(port))
						got := parsed.Mitm.ShouldHandle(port) && parsed.Mitm.ShouldHandleDomain(domain)
						if got != tc.want[address] {
							t.Errorf("intercepts %s = %t, want %t\n%s", address, got, tc.want[address], merged)
						}
					}
				}
			}
		})
	}
}

func TestMergeProfilesRejectsActivatingDisabledMITMEntries(t *testing.T) {
	const active = "mitm: {enable: true, domain: [a.example], ports: [443]}"
	const disabled = "mitm:\n  enable: false\n  domain: [a.example]\n  ports: [443]\n"
	for field, entries := range map[string]string{
		"rules": "  rules: [{url: 'https://a.example/', action: reject}]\n",
		"jobs":  "  jobs: [{name: sample, cron: '0 * * * *', script: 'function main() {}'}]\n",
	} {
		t.Run(field, func(t *testing.T) {
			for _, source := range []string{disabled, strings.Replace(disabled, "  enable: false\n", "", 1)} {
				for _, pair := range [][]string{{active, source + entries}, {source + entries, active}} {
					input, err := json.Marshal(pair)
					if err != nil {
						t.Fatal(err)
					}
					if merged, err := MergeProfiles(input); err == nil || !strings.Contains(err.Error(), "mitm."+field) {
						t.Fatalf("expected refusal to activate mitm.%s, got %v\n%s", field, err, merged)
					}
				}
			}
		})
	}
	const disabledEntries = disabled + "  rules: [{url: 'https://a.example/', action: reject, enabled: false}]\n  jobs: [{name: sample, enabled: false}]\n"
	for _, pair := range [][]string{{active, disabledEntries}, {disabledEntries, active}} {
		merged := mergeProfiles(t, pair...)
		raw, err := config.UnmarshalRawConfig([]byte(merged))
		if err != nil {
			t.Fatal(err)
		}
		parsed, err := config.ParseRawConfig(raw)
		if err != nil {
			t.Fatal(err)
		}
		if parsed.Mitm.Rules.SearchInRequest(func(C.Rewrite) bool { return true }) || len(parsed.ScriptJobs) != 0 {
			t.Fatalf("individually disabled entries became active:\n%s", merged)
		}
	}
}

func TestMergeProfilesSkipsEmptyContribution(t *testing.T) {
	a := "proxies:\n  - {name: A, type: ss, server: a, port: 1, cipher: aes-256-gcm, password: x}\n"
	b := "mitm:\n  enable: false\n"
	merged := mergeProfiles(t, a, b)
	if strings.Contains(merged, "mitm") {
		t.Errorf("an enable:false-only block should not add a mitm section:\n%s", merged)
	}
}

func TestMergeProfilesPassesMihomoValidation(t *testing.T) {
	// Keep the fixture free of proxy providers so validation never
	// depends on remote URLs.
	const a = `mode: rule
proxies:
  - name: Alpha
    type: ss
    server: a.example
    port: 8388
    cipher: aes-256-gcm
    password: "alpha-pass"
proxy-groups:
  - name: Select
    type: select
    proxies: [Alpha, DIRECT]
rules:
  - MATCH,Select
`
	const b = `proxies:
  - name: Beta
    type: vmess
    server: b.example
    port: 443
    uuid: b831381d-6323-4f0b-8925-0245be5b1a3b
    alterId: 0
    cipher: auto
proxy-groups:
  - name: Select
    type: select
    proxies: [Beta]
rules:
  - DOMAIN-SUFFIX,example.org,DIRECT
  - MATCH,Select
mitm:
  enable: true
  domain: [b.example]
`
	merged := mergeProfiles(t, a, b)
	SetHomeDir(t.TempDir())
	if err := Validate([]byte(merged)); err != nil {
		t.Fatalf("merged profile is invalid for mihomo: %v\n%s", err, merged)
	}
}

func TestMergeProfilesFillsNullSectionsWithoutReplacingNamedEntries(t *testing.T) {
	merged := mergeProfiles(t,
		"proxies: null # nodes\nrules: ~\nproxy-providers: null\nrule-providers: {original: null}\n",
		"proxies: [{name: A}]\nrules: ['MATCH,A']\nproxy-providers: {first: {}}\nrule-providers: {original: {}, next: {}}\n",
		"proxies: null\nrules: ['MATCH,A', 'DOMAIN,example.org,A']\nproxy-providers: null\n")
	root := mergedRoot(t, merged)
	if !strings.Contains(merged, "# nodes") || !slices.Equal(mappingNames(t, root["proxies"]), []string{"A"}) {
		t.Fatalf("expected the original comment and the new node:\n%s", merged)
	}
	if !slices.Equal(stringList(t, root["rules"]), []string{"DOMAIN,example.org,A", "MATCH,A"}) {
		t.Fatalf("unexpected rule order or duplicates:\n%s", merged)
	}
	providers := root["rule-providers"].(map[string]any)
	if len(providers) != 2 || providers["original"] != nil || providers["next"] == nil ||
		root["proxy-providers"].(map[string]any)["first"] == nil {
		t.Fatalf("unexpected provider merge:\n%s", merged)
	}
}

func TestMergeProfilesErrors(t *testing.T) {
	valid := "proxies:\n  - {name: A, type: ss, server: a, port: 1, cipher: aes-256-gcm, password: x}\n"
	cases := []struct {
		name    string
		sources []string
		want    string
	}{
		{"single profile", []string{valid}, "at least two"},
		{"empty source", []string{valid, "  \n"}, "profile 2 is empty"},
		{"null source", []string{valid, "null\n"}, "profile 2 is empty"},
		{"broken YAML", []string{valid, "proxies: ["}, "profile 2"},
		{"non-mapping root", []string{valid, "- one\n- two\n"}, "expected a YAML mapping"},
		{"multiple documents", []string{valid, valid + "---\n" + valid}, "single YAML document"},
		{"anchored proxy", []string{valid, "x: &anchor\n  type: ss\nproxies:\n  - *anchor\n"}, "anchors or aliases"},
		{"proxy without name", []string{valid, "proxies:\n  - type: ss\n"}, "needs a name"},
		{"proxy list of scalars", []string{valid, "proxies:\n  - plain\n"}, "mapping with a name"},
		{"duplicate top-level key", []string{valid, "proxies: []\nproxies: []\n"}, "duplicate top-level document"},
		{"providers not a mapping", []string{valid, "proxy-providers: [a]\n"}, "must be a mapping"},
		{"mitm not a mapping", []string{valid, "mitm: [a]\n"}, "must be a mapping"},
		{"rules not a list", []string{valid, "rules: {a: b}\n"}, "must be a list"},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			input, err := json.Marshal(tc.sources)
			if err != nil {
				t.Fatal(err)
			}
			_, err = MergeProfiles(input)
			if err == nil {
				t.Fatalf("expected an error containing %q", tc.want)
			}
			if !strings.Contains(err.Error(), tc.want) {
				t.Errorf("error = %q, want it to contain %q", err.Error(), tc.want)
			}
		})
	}
}

func TestMergeProfilesRejectsAnchoredBaseSection(t *testing.T) {
	a := "proxies: &base\n  - {name: A, type: ss, server: a, port: 1, cipher: aes-256-gcm, password: x}\n"
	b := "proxies:\n  - {name: B, type: ss, server: b, port: 2, cipher: aes-256-gcm, password: x}\n"
	input, _ := json.Marshal([]string{a, b})
	_, err := MergeProfiles(input)
	if err == nil || !strings.Contains(err.Error(), "anchor") {
		t.Errorf("error = %v, want the anchored base list rejected", err)
	}
}

func TestMergeProfilesRejectsInheritedMergedFields(t *testing.T) {
	for _, tc := range []struct{ inherited, explicit string }{
		{"defaults: &defaults {rules: ['DOMAIN,example.org,REJECT']}\n<<: *defaults", "rules: ['MATCH,DIRECT']"},
		{"mitm: {<<: {enable: true, domain: [a.example], ports: [443]}}", "mitm: {enable: true, domain: [b.example], ports: [8443]}"},
		{"proxy-groups: [{name: Pick, type: select, <<: {proxies: [REJECT]}}]", "proxy-groups: [{name: Pick, type: select, proxies: [DIRECT]}]"},
		{"rule-providers: {<<: {sites: {type: inline, behavior: domain, payload: [example.org]}}}", "rule-providers: {other: {type: inline, behavior: domain, payload: [other.example]}}"},
	} {
		for _, pair := range [][]string{{tc.inherited, tc.explicit}, {tc.explicit, tc.inherited}} {
			input, err := json.Marshal(pair)
			if err != nil {
				t.Fatal(err)
			}
			merged, err := MergeProfiles(input)
			if err == nil || !strings.Contains(err.Error(), "YAML merge keys") {
				t.Errorf("expected explicit rejection of YAML inheritance, got %v\n%s", err, merged)
			}
		}
	}
}

func TestMergeProfilesKeepsRuleDependencies(t *testing.T) {
	const base = `rules: ["MATCH,DIRECT"]`
	const other = `rule-providers:
  sites: {type: inline, behavior: domain, payload: [example.org]}
sub-rules:
  block: ["RULE-SET,sites,REJECT"]
rules: ["SUB-RULE,(NETWORK,TCP),block"]`
	SetHomeDir(t.TempDir())
	for _, input := range []string{base, other, mergeProfiles(t, base, other)} {
		if err := Validate([]byte(input)); err != nil {
			t.Fatalf("invalid rules: %v\n%s", err, input)
		}
	}
}

func TestMergeGroupsCombinesProvidersAndExplicitMembers(t *testing.T) {
	a := `proxy-groups: [{name: Pick, type: select, use: [A]}]`
	b := `proxy-groups: [{name: Pick, type: select, use: [B, A], proxies: [DIRECT]}]`
	for _, pair := range [][]string{{a, b}, {b, a}} {
		root := mergedRoot(t, mergeProfiles(t, pair...))
		group := root["proxy-groups"].([]any)[0].(map[string]any)
		want := []string{"A", "B"}
		if pair[0] == b {
			want = []string{"B", "A"}
		}
		if got := stringList(t, group["use"]); !slices.Equal(got, want) {
			t.Errorf("use = %v, want %v", got, want)
		}
		if got := stringList(t, group["proxies"]); !slices.Equal(got, []string{"DIRECT"}) {
			t.Errorf("proxies = %v", got)
		}
	}
}

func TestMergeProfilesReadsYAMLBoolean(t *testing.T) {
	for _, value := range []string{"True", "TRUE"} {
		merged := mergeProfiles(t, "mitm: {enable: false}", "mitm: {enable: "+value+"}")
		if mergedRoot(t, merged)["mitm"].(map[string]any)["enable"] != true {
			t.Errorf("enable: %s was lost", value)
		}
	}
}
