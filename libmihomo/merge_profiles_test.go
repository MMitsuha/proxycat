package libmihomo

import (
	"encoding/json"
	"strconv"
	"strings"
	"testing"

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
  enable: false
  domain:
    - a.example
    - b.example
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

func equalStrings(a, b []string) bool {
	if len(a) != len(b) {
		return false
	}
	for i := range a {
		if a[i] != b[i] {
			return false
		}
	}
	return true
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
	if names := mappingNames(t, proxies); !equalStrings(names, []string{"Alpha", "Shared", "Beta"}) {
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
	if names := mappingNames(t, groups); !equalStrings(names, []string{"Select", "Auto"}) {
		t.Fatalf("group names = %v, want [Select Auto]", names)
	}
	for _, entry := range groups.([]any) {
		mapping := entry.(map[string]any)
		if mapping["name"] != "Select" {
			continue
		}
		members := stringList(t, mapping["proxies"])
		if !equalStrings(members, []string{"Alpha", "Shared", "DIRECT", "Beta"}) {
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
	if !equalStrings(rules, wantRules) {
		t.Errorf("rules = %v, want %v", rules, wantRules)
	}

	mitm, ok := root["mitm"].(map[string]any)
	if !ok {
		t.Fatalf("merged output has no mitm block:\n%s", merged)
	}
	if enabled, ok := mitm["enable"].(bool); !ok || !enabled {
		t.Errorf("mitm.enable = %#v, want true (any profile enabling wins)", mitm["enable"])
	}
	if domain := stringList(t, mitm["domain"]); !equalStrings(domain, []string{"a.example", "b.example"}) {
		t.Errorf("mitm.domain = %v, want [a.example b.example]", domain)
	}
	if ports := stringList(t, mitm["ports"]); !equalStrings(ports, []string{"443", "80"}) {
		t.Errorf("mitm.ports = %v, want [443 80]", ports)
	}
	ruleList, ok := mitm["rules"].([]any)
	if !ok || len(ruleList) != 2 {
		t.Fatalf("mitm.rules = %#v, want both distinct rules", mitm["rules"])
	}
}

func TestMergeProfilesDeduplicatesIdenticalMITMRules(t *testing.T) {
	a := "mitm:\n  rules:\n    - url: \"https://same.example/r.js\"\n      action: reject\n"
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
	if domain := stringList(t, mitm["domain"]); !equalStrings(domain, []string{"b.example"}) {
		t.Errorf("mitm.domain = %v", domain)
	}
}

func TestMergeProfilesKeepsFirstMITMDomainsWhenLaterDisables(t *testing.T) {
	a := "mitm:\n  enable: true\n  domain: [a.example]\n"
	b := "mitm:\n  enable: false\n  domain: [b.example]\n"
	merged := mergeProfiles(t, a, b)
	root := mergedRoot(t, merged)
	mitm := root["mitm"].(map[string]any)
	if enabled, _ := mitm["enable"].(bool); !enabled {
		t.Error("mitm.enable should stay true")
	}
	if domain := stringList(t, mitm["domain"]); !equalStrings(domain, []string{"a.example", "b.example"}) {
		t.Errorf("mitm.domain = %v, want both profiles' domains", domain)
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
  - GEOIP,CN,DIRECT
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
		if got := stringList(t, group["use"]); !equalStrings(got, want) {
			t.Errorf("use = %v, want %v", got, want)
		}
		if got := stringList(t, group["proxies"]); !equalStrings(got, []string{"DIRECT"}) {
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
