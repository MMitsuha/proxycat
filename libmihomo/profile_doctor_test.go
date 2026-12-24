package libmihomo

import (
	"encoding/json"
	"reflect"
	"strings"
	"testing"
)

func doctorResults(t *testing.T, source string, settings string) []doctorFinding {
	t.Helper()
	data, err := DiagnoseProfile(source, []byte(settings))
	if err != nil {
		t.Fatal(err)
	}
	var findings []doctorFinding
	if err := json.Unmarshal(data, &findings); err != nil || findings == nil {
		t.Fatalf("invalid report %q: %v", data, err)
	}
	return findings
}

func TestProfileDoctorRuleOrder(t *testing.T) {
	input := `rules:
  - DOMAIN-SUFFIX,Example.com,DIRECT
  - DOMAIN,cdn.example.com,REJECT
  - DOMAIN,notexample.com,REJECT
  - DOMAIN,notexample.com,REJECT # exact duplicate
  - MATCH,PASS
  - DOMAIN,ok.org,REJECT
  - MATCH,DIRECT
  - DOMAIN,other.org,REJECT
  - DOMAIN,www.example.com,REJECT
sub-rules:
  separate:
    - DOMAIN,other.org,REJECT
`
	want := []doctorFinding{
		{Code: "shadowedRule", Line: 3, RelatedLine: 2},
		{Code: "duplicateRule", Line: 5, RelatedLine: 4},
		{Code: "shadowedRule", Line: 9, RelatedLine: 8},
		{Code: "shadowedRule", Line: 10, RelatedLine: 2},
	}
	if got := doctorResults(t, input, "{}"); !reflect.DeepEqual(got, want) {
		t.Fatalf("findings = %+v, want %+v", got, want)
	}
}

func TestProfileDoctorAliasesAndDNS(t *testing.T) {
	input := `members: &members [Exit]
proxies:
  - {name: "DNS hop", type: direct}
  - {name: Exit, type: direct}
proxy-groups:
  - {name: Route, type: select, proxies: *members}
dns:
  nameserver: ['https://example.org/dns-query#DNS%20hop&h3=true']
rules:
  - &route MATCH,Route
  - *route
`
	want := []doctorFinding{{Code: "duplicateRule", Line: 11, RelatedLine: 10}}
	if got := doctorResults(t, input, "{}"); !reflect.DeepEqual(got, want) {
		t.Fatalf("findings = %+v, want %+v", got, want)
	}
}

func TestProfileDoctorReferences(t *testing.T) {
	input := `proxies:
  - {name: leaf, type: direct}
  - {name: via, type: direct, dialer-proxy: leaf}
  - {name: spare, type: direct}
  - {name: nested, type: direct}
proxy-groups:
  - {name: main, type: select, proxies: [via, missing]}
  - {name: spare-group, type: select, proxies: [DIRECT]}
rules:
  - 'AND,((NETWORK,TCP),(DST-PORT,443)),main'
  - 'SUB-RULE,(DOMAIN,example.org),vpn'
  - MATCH,absent
sub-rules:
  vpn:
    - MATCH,nested
`
	want := []doctorFinding{
		{Code: "unusedNode", Line: 4, Subject: "spare"},
		{Code: "missingTarget", Line: 7, Subject: "missing"},
		{Code: "unusedGroup", Line: 8, Subject: "spare-group"},
		{Code: "missingTarget", Line: 12, Subject: "absent"},
	}
	if got := doctorResults(t, input, "{}"); !reflect.DeepEqual(got, want) {
		t.Fatalf("findings = %+v, want %+v", got, want)
	}
}

func TestProfileDoctorNoSpeculativeWarnings(t *testing.T) {
	// A group may pass through or lack UDP support. Even MATCH is not
	// conclusive in that case. Never initialize geodata or a remote provider.
	input := `proxies:
  - {name: dynamic, type: direct}
proxy-providers:
  remote: {type: http, url: 'https://example.invalid/subscription'}
proxy-groups:
  - {name: All, type: select, include-all: true, filter: '.*'}
  - {name: Other, type: select, use: [remote]}
rules:
  - 'GEOSITE,example,Other'
  - 'OR,((GEOIP,CN),(IP-ASN,1234)),All'
  - MATCH,All
  - MATCH,DIRECT
`
	if got := doctorResults(t, input, "{}"); len(got) != 0 {
		t.Fatalf("unexpected findings: %+v", got)
	}
}

func TestProfileDoctorOverridesAndPlatform(t *testing.T) {
	input := `log-level: debug
secret: do-not-display
dns: {enable: true, enhanced-mode: fake-ip}
proxycat-ios-route-mode: profile
tun:
  stack: system
  route-address: [192.0.2.0/24]
  mtu: 1500
profile: {store-selected: false}
geodata-loader: standard
`
	want := []doctorFinding{
		{Code: "override", Line: 1, Subject: "log-level", Value: "warning"},
		{Code: "controller", Line: 2, Subject: "secret"},
		{Code: "override", Line: 3, Subject: "dns.enhanced-mode", Value: "redir-host"},
		{Code: "scopedRoutes", Line: 4, Subject: "proxycat-ios-route-mode"},
		{Code: "override", Line: 6, Subject: "tun.stack", Value: "gvisor"},
		{Code: "override", Line: 9, Subject: "profile.store-selected", Value: "true"},
		{Code: "override", Line: 10, Subject: "geodata-loader", Value: "memconservative"},
	}
	if got := doctorResults(t, input, "{}"); !reflect.DeepEqual(got, want) {
		t.Fatalf("findings = %+v, want %+v", got, want)
	}
	const settings = `{"disableExternalController":false, "logLevel":0}`
	if got := doctorResults(t, "log-level: debug\nexternal-controller: 127.0.0.1:9090\n", settings); len(got) != 0 {
		t.Fatalf("matching settings reported as overrides: %+v", got)
	}
}

func TestProfileDoctorErrors(t *testing.T) {
	for _, tc := range []struct {
		source, code string
		line         int
	}{
		{"", "invalidYAML", 0},
		{"# comment only", "invalidYAML", 0},
		{"tun:\n  mtu: do-not-display\n", "invalidYAML", 2},
		{"rules:\n - 'IP-CIDR,bad,DIRECT'\n", "invalidRule", 2},
		{"rules:\n - 'RULE-SET,unknown,DIRECT'\n", "missingProvider", 2},
		{"proxy-groups:\n - {name: Bad, type: select}\n", "invalidDefinition", 2},
		{"proxies:\n - {name: Invalid, type: nonexistent}\n", "invalidDefinition", 2},
		{"proxycat-ios-route-mode: profile", "invalidRoutes", 1},
		{"tun: {route-address: [10.0.0.0/8]}", "ignoredRoute", 1},
	} {
		got := doctorResults(t, tc.source, "{}")
		if len(got) != 1 || got[0].Code != tc.code || got[0].Line != tc.line {
			t.Errorf("%q: got %+v, want %s on line %d", tc.source, got, tc.code, tc.line)
		}
		data, _ := json.Marshal(got)
		if strings.Contains(string(data), "do-not-display") {
			t.Errorf("report echoed invalid field contents: %s", data)
		}
	}
}
