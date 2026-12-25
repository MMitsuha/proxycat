package libmihomo

import (
	"encoding/json"
	"testing"
)

func simulateRuleTest(t *testing.T, yaml, input string) ruleTestResult {
	t.Helper()
	out, err := RunRuleTests(yaml, nil, []byte(input))
	if err != nil {
		t.Fatal(err)
	}
	var results []ruleTestResult
	if err := json.Unmarshal(out, &results); err != nil || len(results) != 1 {
		t.Fatalf("result %s %v", out, err)
	}
	return results[0]
}

func TestRuleSimulationMetadataAndTrace(t *testing.T) {
	const profile = "rules:\n  - DOMAIN,ignored.test,DIRECT\n  - MATCH,PASS\n  - AND,((SRC-IP-CIDR,192.0.2.0/24),(SRC-PORT,9020),(PROCESS-NAME,Client),(PROCESS-PATH-REGEX,^/opt/),(IN-NAME,tunnel),(IN-PORT,7000),(IN-TYPE,TUN),(IN-USER,test),(DSCP,0),(UID,1001),(NETWORK,QUIC)),REJECT\n  - MATCH,DIRECT"
	got := simulateRuleTest(t, profile, `{"trace":true,"cases":[{"network":"QUIC","destination":"demo.test","metadata":{"sourceIP":"192.0.2.12","sourcePort":"9020","processPath":"/opt/Client","inboundName":"tunnel","inboundPort":"7000","inboundType":"Tun","inboundUser":"test","dscp":"0","uid":"1001"}}]}`)
	if got.Policy != "REJECT" || got.Match.Line != 4 || len(got.Issues) != 0 || len(got.Trace) != 3 || got.Trace[0].Reason != "domainMismatch" || got.Trace[1].Reason != "pass" || got.Trace[2].Reason != "match" {
		t.Fatalf("%+v", got)
	}
}

func TestRuleSimulationMissingAndInvalidContext(t *testing.T) {
	got := simulateRuleTest(t, "rules: ['IN-TYPE,HTTP,REJECT','DSCP,0,REJECT','PROCESS-PATH,/a,REJECT','MATCH,DIRECT']", `{"trace":true,"cases":[{"network":"TCP","destination":"test.org"}]}`)
	if got.Policy != "DIRECT" || len(got.Trace) != 4 || len(got.Issues) != 2 || got.Trace[2].Reason != "process" {
		t.Fatalf("%+v", got)
	}
	for _, meta := range []string{`"sourceIP":"bad"`, `"sourcePort":"0"`, `"inboundPort":"65536"`, `"inboundType":"invalid"`, `"dscp":"64"`, `"uid":"-1"`, `"destinationIP":"host"`} {
		got := simulateRuleTest(t, "rules: ['MATCH,DIRECT']", `{"cases":[{"network":"TCP","destination":"test.org","metadata":{`+meta+`}}]}`)
		if got.Error == "" || got.Match != nil {
			t.Fatal(meta, got)
		}
	}
}

func TestRuleSimulationDNSReplayAndSubrule(t *testing.T) {
	const yaml = "sub-rules:\n  web:\n    - IP-CIDR,192.0.2.0/24,REJECT\nrules:\n  - SUB-RULE,(DOMAIN,one.test),web\n  - MATCH,DIRECT"
	r := simulateRuleTest(t, yaml, `{"trace":true,"cases":[{"destination":"one.test","network":"TCP"}],"resolvedIPs":["192.0.2.5"]}`)
	if r.Policy != "REJECT" || r.Match.Scope != "web" || len(r.Trace) != 2 || r.Trace[0].Reason != "enter" || r.Host != "one.test" {
		t.Fatalf("%+v", r)
	}
	got := simulateRuleTest(t, "rules: ['IP-CIDR,192.0.2.0/24,REJECT,no-resolve','MATCH,DIRECT']", `{"cases":[{"destination":"one.test","network":"TCP"}],"resolvedIPs":["192.0.2.5"]}`)
	if got.Policy != "DIRECT" || len(got.Trace) != 0 {
		t.Fatal(got)
	}
}
