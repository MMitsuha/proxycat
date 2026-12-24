package libmihomo

import (
	"encoding/json"
	"strings"
	"testing"
)

func runRuleTestBatch(t *testing.T, source string, modules []moduleInput, cases ...ruleTestInput) []ruleTestResult {
	t.Helper()
	request, err := json.Marshal(cases)
	if err != nil {
		t.Fatal(err)
	}
	var catalog []byte
	if modules != nil {
		catalog, err = json.Marshal(modules)
		if err != nil {
			t.Fatal(err)
		}
	}
	data, err := RunRuleTests(source, catalog, request)
	if err != nil {
		t.Fatal(err)
	}
	var results []ruleTestResult
	if err := json.Unmarshal(data, &results); err != nil || len(results) != len(cases) {
		t.Fatalf("unexpected response: %s, %v", data, err)
	}
	return results
}

func TestRuleTestFirstMatchAndBatchOrder(t *testing.T) {
	const profile = `proxy-groups: [{name: Choice, type: select, proxies: [DIRECT]}]
rules:
  - AND,((NETWORK,UDP),(DST-PORT,53/2000-2100)),REJECT
  - DOMAIN-SUFFIX,example.com,Choice
  - DOMAIN-WILDCARD,*.test.org,REJECT-DROP
  - IP-CIDR6,2001:db8::/32,DIRECT
  - MATCH,REJECT`
	results := runRuleTestBatch(t, profile, nil,
		ruleTestInput{"https://WWW.Example.com./private?key=private", "TCP", ""},
		ruleTestInput{"example.com:2048", "UDP", ""},
		ruleTestInput{"http://test.test.org/path", "TCP", ""},
		ruleTestInput{"[2001:db8::123]:999", "UDP", ""},
		ruleTestInput{"2001:db8::23", "UDP", "53"},
		ruleTestInput{"https://192.0.2.1:8443", "TCP", "1234"},
	)
	for i, position := range []int{2, 1, 3, 4, 1, 5} {
		r := results[i]
		if r.Error != "" || len(r.Issues) != 0 || r.Match == nil || r.Match.Position != position || r.Match.Module {
			t.Errorf("case %d: %+v", i, r)
		}
	}
	if got := results[0]; got.Host != "www.example.com" || got.Port != 443 || got.Policy != "Choice" || !got.Group {
		t.Errorf("group: %+v", got)
	}
	if results[2].Port != 80 || results[3].Port != 999 || results[5].Port != 1234 {
		t.Errorf("port inference/override: %+v", results)
	}
}

func TestRuleTestUnresolvedBeforeCandidate(t *testing.T) {
	const profile = `rule-providers:
  remote: {type: http, url: "https://unreachable.invalid/rules", behavior: domain}
rules:
  - NOT,((RULE-SET,remote)),REJECT
  - IP-CIDR,192.0.2.0/24,REJECT
  - GEOIP,CN,DIRECT
  - GEOSITE,CN,DIRECT
  - PROCESS-NAME,Example,REJECT
  - IP-SUFFIX,192.0.2.1/8,DIRECT,no-resolve
  - IN-PORT,7890,DIRECT
  - SUB-RULE,(DOMAIN,example.com),other
  - MATCH,DIRECT`
	r := runRuleTestBatch(t, profile, nil, ruleTestInput{"example.com", "TCP", ""})[0]
	if r.Match == nil || r.Match.Position != 9 || r.Policy != "DIRECT" {
		t.Fatalf("missing candidate: %+v", r)
	}
	var reasons []string
	for _, issue := range r.Issues {
		reasons = append(reasons, issue.Reason)
	}
	if strings.Join(reasons, ",") != "provider,dns,geo,process,address,context,unsupported" || r.Issues[0].Rule.Position != 1 {
		t.Fatalf("lost uncertainty: %+v", r.Issues)
	}
}

func TestRuleTestLogicalShortCircuitAndLocalAddresses(t *testing.T) {
	const profile = `hosts:
  "api.example.org": 192.0.2.10
  "multi.example.org": [192.0.2.10, 198.51.100.1]
rules:
  - AND,((GEOSITE,CN),(NETWORK,UDP)),DIRECT
  - OR,((IP-CIDR,192.0.2.0/24,no-resolve),(DOMAIN-KEYWORD,test)),REJECT
  - GEOIP,LAN,DIRECT
  - MATCH,REJECT-DROP`
	results := runRuleTestBatch(t, profile, nil,
		ruleTestInput{"api.example.org", "TCP", ""},
		ruleTestInput{"multi.example.org", "TCP", ""},
		ruleTestInput{"test.org", "TCP", ""},
		ruleTestInput{"10.1.2.3", "TCP", ""},
	)
	if results[1].Policy != "REJECT-DROP" || len(results[1].Issues) == 0 {
		t.Errorf("ambiguous hosts: %+v", results[1])
	}
	for _, i := range []int{0, 2, 3} {
		got := results[i]
		if len(got.Issues) != 0 || got.Match == nil || got.Match.Position != map[int]int{0: 2, 2: 2, 3: 3}[i] {
			t.Errorf("case %d: %+v", i, got)
		}
	}
}

func TestRuleTestModuleOrderAndPermission(t *testing.T) {
	const profile = "rules: ['DOMAIN,one.example.org,DIRECT', 'MATCH,REJECT-DROP']"
	modules := []moduleInput{
		{Enabled: true, Source: "[Rule]\nDOMAIN,two.example.org,DIRECT"},
		{Enabled: true, AllowPolicy: true, Source: "[Rule]\nDOMAIN,one.example.org,REJECT"},
	}
	results := runRuleTestBatch(t, profile, modules,
		ruleTestInput{"one.example.org", "TCP", ""},
		ruleTestInput{"two.example.org", "TCP", ""},
	)
	if r := results[0]; r.Match == nil || !r.Match.Module || r.Match.Position != 1 || r.Policy != "REJECT" {
		t.Errorf("module priority: %+v", r)
	}
	if r := results[1]; r.Match == nil || r.Match.Module || r.Match.Position != 2 || r.Policy != "REJECT-DROP" {
		t.Errorf("profile position: %+v", r)
	}
}

func TestRuleTestModeBypassFallbackAndPass(t *testing.T) {
	input := ruleTestInput{"example.org", "TCP", ""}
	for _, mode := range []string{"direct", "global"} {
		r := runRuleTestBatch(t, "mode: "+mode+"\nrules: ['MATCH,REJECT']", nil, input)[0]
		if r.Match != nil || r.Policy != strings.ToUpper(mode) || r.Mode != mode {
			t.Errorf("mode %s: %+v", mode, r)
		}
	}
	r := runRuleTestBatch(t, "rules: ['DOMAIN,example.org,PASS','DOMAIN,other.org,REJECT']", nil, input)[0]
	if r.Match != nil || r.Policy != "DIRECT" || len(r.Issues) != 0 {
		t.Errorf("default: %+v", r)
	}
}

func TestRuleTestInvalidInputAndIDNA(t *testing.T) {
	for _, invalid := range []string{
		"", "https://", "https://user:secret@example.com", "[]", "a b.com", "a..b", "[example.org]",
		"192.168.1.555", "example.com:0", "example.com:65536", "bad:port", "example.com:", "ftp://example.com",
	} {
		r := runRuleTestBatch(t, "rules: ['MATCH,REJECT']", nil, ruleTestInput{invalid, "TCP", ""})[0]
		if r.Error == "" || r.Policy != "" || r.Match != nil {
			t.Errorf("accepted %q: %+v", invalid, r)
		}
	}
	results := runRuleTestBatch(t, `rules: ['DOMAIN-REGEX,^xn--bcher-kva\.de$,REJECT']`, nil,
		ruleTestInput{"https://bücher.de", "TCP", ""},
		ruleTestInput{"example.org", "ICMP", ""},
		ruleTestInput{"example.org", "UDP", "70000"},
	)
	if results[0].Policy != "REJECT" || results[1].Error != "network" || results[2].Error != "port" {
		t.Errorf("per-case validation: %+v", results)
	}
}
