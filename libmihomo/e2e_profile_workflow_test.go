package libmihomo

import (
	"encoding/json"
	"slices"
	"strings"
	"testing"
)

func TestE2EProfileLifecycleWorkflow(t *testing.T) {
	// Stage 1: Inspect proxy schema, import a real VLESS link, and validate base profiles.
	schemaJSON, err := ProxyEditorSchema()
	if err != nil {
		t.Fatalf("ProxyEditorSchema: %v", err)
	}
	var schema map[string][]proxyOptionDescriptor
	if err := json.Unmarshal(schemaJSON, &schema); err != nil {
		t.Fatalf("decode proxy schema: %v", err)
	}
	for _, proto := range []string{"vless", "trojan", "ss", "http", "socks5", "direct"} {
		if len(schema[proto]) == 0 {
			t.Fatalf("proxy schema missing protocol %q", proto)
		}
	}

	importedJSON, err := ImportProxyLink("vless://11111111-2222-3333-4444-555555555555@edge.e2e.test:443?security=tls&sni=edge.e2e.test&type=ws&path=%2Fws#Edge-VLESS")
	if err != nil {
		t.Fatalf("ImportProxyLink: %v", err)
	}
	var imported struct {
		Fields   map[string]string `json:"fields"`
		Template string            `json:"template"`
	}
	if err := json.Unmarshal(importedJSON, &imported); err != nil {
		t.Fatalf("decode imported proxy: %v", err)
	}
	if imported.Fields["type"] != "vless" || imported.Fields["server"] != "edge.e2e.test" || imported.Fields["name"] != "Edge-VLESS" || imported.Template == "" {
		t.Fatalf("unexpected imported proxy: %+v", imported)
	}

	// Base profile intentionally contains doctor findings first so Stage 2 verifies diagnosis.
	profileADirty := `# Base profile comment
log-level: info
external-controller: 0.0.0.0:9090
proxies:
  - {name: Node-A, type: direct}
  - {name: OrphanNode, type: direct}
proxy-groups:
  - {name: Proxy, type: select, proxies: [Node-A]}
  - {name: Streaming, type: select, proxies: [Proxy, DIRECT]}
rule-providers:
  corp:
    type: inline
    behavior: domain
    payload:
      - "+.corp.internal.test"
sub-rules:
  internal:
    - DOMAIN,vault.corp.internal.test,Proxy
    - MATCH,DIRECT
mitm:
  enable: true
  domain:
    - api.e2e.test
  ports:
    - 443
  rules:
    - url: '^https://api\.e2e\.test/v1'
      action: reject-dict
rules:
  - DOMAIN,media.e2e.test,Streaming
  - DOMAIN-SUFFIX,e2e.test,DIRECT
  - DOMAIN,shadowed.e2e.test,DIRECT
  - SUB-RULE,(RULE-SET,corp),internal
  - MATCH,Proxy
`

	profileB := `proxies:
  - {name: Node-A, type: direct}
  - {name: Node-B, type: direct}
proxy-groups:
  - {name: Proxy, type: select, proxies: [Node-B]}
  - {name: Backup, type: select, proxies: [Node-B, DIRECT]}
rule-providers:
  corp:
    type: inline
    behavior: domain
    payload:
      - "+.ignored-duplicate.test"
  extra:
    type: inline
    behavior: ipcidr
    payload:
      - "198.51.100.0/24"
mitm:
  enable: true
  domain:
    - api.e2e.test
  ports:
    - 443
  rules:
    - url: '^https://api\.e2e\.test/v2'
      action: reject-array
  jobs:
    - name: sync-job
      kind: generic
      script: 'function run() { return "synced"; }'
rules:
  - RULE-SET,extra,Backup
  - MATCH,DIRECT
`

	if err := Validate([]byte(profileADirty)); err != nil {
		t.Fatalf("Validate(profileADirty): %v", err)
	}
	if err := Validate([]byte(profileB)); err != nil {
		t.Fatalf("Validate(profileB): %v", err)
	}

	// Stage 2: Run Profile Doctor on dirty profile, verify expected findings, then fix & re-diagnose.
	settingsJSON, _ := json.Marshal(defaultSettings())
	diagRaw, err := DiagnoseProfile(profileADirty, settingsJSON)
	if err != nil {
		t.Fatalf("DiagnoseProfile(dirty): %v", err)
	}
	var findings []doctorFinding
	if err := json.Unmarshal(diagRaw, &findings); err != nil {
		t.Fatalf("decode doctor findings: %v", err)
	}
	hasFinding := func(list []doctorFinding, code, subject string) bool {
		return slices.ContainsFunc(list, func(f doctorFinding) bool {
			return f.Code == code && (subject == "" || f.Subject == subject) && f.Line > 0
		})
	}
	for _, want := range []struct{ code, subject string }{
		{"unusedNode", "OrphanNode"},
		{"shadowedRule", ""},
		{"override", "log-level"},
		{"controller", "external-controller"},
	} {
		if !hasFinding(findings, want.code, want.subject) {
			t.Fatalf("missing doctor finding (%s, %s) in %+v", want.code, want.subject, findings)
		}
	}

	profileAClean := strings.NewReplacer(
		"log-level: info\n", "",
		"external-controller: 0.0.0.0:9090\n", "",
		"  - {name: OrphanNode, type: direct}\n", "",
		"  - DOMAIN-SUFFIX,e2e.test,DIRECT\n  - DOMAIN,shadowed.e2e.test,DIRECT\n",
		"  - DOMAIN,shadowed.e2e.test,DIRECT\n  - DOMAIN-SUFFIX,e2e.test,DIRECT\n",
	).Replace(profileADirty)

	cleanDiagRaw, err := DiagnoseProfile(profileAClean, settingsJSON)
	if err != nil {
		t.Fatalf("DiagnoseProfile(clean): %v", err)
	}
	var cleanFindings []doctorFinding
	if err := json.Unmarshal(cleanDiagRaw, &cleanFindings); err != nil {
		t.Fatalf("decode clean findings: %v", err)
	}
	if len(cleanFindings) != 0 {
		t.Fatalf("expected zero findings on cleaned profile, got %+v", cleanFindings)
	}

	// Stage 3: Merge Profile A + Profile B and validate merged document.
	mergeInput, _ := json.Marshal([]string{profileAClean, profileB})
	mergedBytes, err := MergeProfiles(mergeInput)
	if err != nil {
		t.Fatalf("MergeProfiles: %v", err)
	}
	merged := string(mergedBytes)
	if !strings.Contains(merged, "# Base profile comment") {
		t.Fatalf("MergeProfiles dropped base comment:\n%s", merged)
	}
	if err := Validate(mergedBytes); err != nil {
		t.Fatalf("Validate(merged): %v\n%s", err, merged)
	}
	// Specific rules from Profile B must appear before MATCH fallbacks.
	if strings.Index(merged, "RULE-SET,extra,Backup") > strings.Index(merged, "MATCH,Proxy") {
		t.Fatalf("expected RULE-SET before MATCH in merged profile:\n%s", merged)
	}
	if strings.Contains(merged, "ignored-duplicate.test") || !strings.Contains(merged, "sync-job") {
		t.Fatalf("merged rule-providers or mitm.jobs incorrect:\n%s", merged)
	}

	// Stage 4: Proxy editing (add imported node to Proxy group) + MITM editing + concurrency check.
	nodesJSON, err := ReadProxyNodes(merged)
	if err != nil {
		t.Fatalf("ReadProxyNodes(merged): %v", err)
	}
	var nodesProj struct {
		Nodes  []map[string]string `json:"nodes"`
		Groups []string            `json:"groups"`
	}
	if err := json.Unmarshal(nodesJSON, &nodesProj); err != nil {
		t.Fatalf("decode ReadProxyNodes: %v", err)
	}
	if len(nodesProj.Nodes) != 2 || !slices.Equal(nodesProj.Groups, []string{"Proxy", "Streaming", "Backup"}) {
		t.Fatalf("unexpected merged proxy projection: %+v", nodesProj)
	}

	withNode, err := PatchProxyNode(merged, "", imported.Template, "Proxy", []byte(`{"udp":"true"}`))
	if err != nil {
		t.Fatalf("PatchProxyNode(add imported): %v", err)
	}
	if !strings.Contains(withNode, "# Base profile comment") {
		t.Fatalf("PatchProxyNode dropped base comment")
	}
	if err := Validate([]byte(withNode)); err != nil {
		t.Fatalf("Validate(withNode): %v", err)
	}

	mitmJSON, err := ReadMitmEditorConfig(withNode)
	if err != nil {
		t.Fatalf("ReadMitmEditorConfig: %v", err)
	}
	var mitmCfg editorConfig
	if err := json.Unmarshal(mitmJSON, &mitmCfg); err != nil {
		t.Fatalf("decode ReadMitmEditorConfig: %v", err)
	}
	if !mitmCfg.Enable || len(mitmCfg.Rules) != 2 || mitmCfg.UnrepresentedRules != 0 || mitmCfg.RulesReadOnlyReason != "" {
		t.Fatalf("unexpected MITM projection: %+v", mitmCfg)
	}

	const newPattern = `^https://cdn\.e2e\.test/rewrite$`
	const newScript = `function rewrite(m) { return m; }`
	if err := ValidateMitmRulePattern(newPattern); err != nil {
		t.Fatalf("ValidateMitmRulePattern: %v", err)
	}
	if err := ValidateMitmRuleScript(newScript); err != nil {
		t.Fatalf("ValidateMitmRuleScript: %v", err)
	}

	mitmCfg.Domain = append(mitmCfg.Domain, "cdn.e2e.test")
	mitmCfg.Rules = append(mitmCfg.Rules, editorRule{
		URL:         newPattern,
		Action:      "response-js",
		Script:      newScript,
		Description: "e2e-js-rule",
	})
	mitmPatch, _ := json.Marshal(map[string]any{"domain": mitmCfg.Domain, "rules": mitmCfg.Rules})
	withMitm, err := PatchMitmEditorConfig(withNode, withNode, mitmPatch)
	if err != nil {
		t.Fatalf("PatchMitmEditorConfig: %v", err)
	}
	if err := Validate([]byte(withMitm)); err != nil {
		t.Fatalf("Validate(withMitm): %v", err)
	}

	// Optimistic concurrency: stale edit on same field must fail; edit on disjoint field must succeed.
	if _, err := PatchMitmEditorConfig(withNode, withMitm, []byte(`{"domain":["conflict.e2e.test"]}`)); err == nil {
		t.Fatal("expected optimistic concurrency conflict on mitm.domain")
	}
	finalProfile, err := PatchMitmEditorConfig(withNode, withMitm, []byte(`{"ports":[80,443]}`))
	if err != nil {
		t.Fatalf("PatchMitmEditorConfig(disjoint ports): %v", err)
	}
	if err := Validate([]byte(finalProfile)); err != nil {
		t.Fatalf("Validate(finalProfile): %v", err)
	}

	// Stage 5: Rule simulation with module catalog, rule location lookup, policy patch & before/after comparison.
	catalogJSON, _ := json.Marshal([]moduleInput{{
		ID:          "mod-policy-e2e",
		Enabled:     true,
		AllowPolicy: true,
		Source:      "[Rule]\nDOMAIN,module-blocked.e2e.test,REJECT\n",
	}})
	if err := ValidateModuleRoutes(catalogJSON); err != nil {
		t.Fatalf("ValidateModuleRoutes: %v", err)
	}

	simBatch, _ := json.Marshal(simulationBatch{
		Trace: true,
		Cases: []simulationCase{
			{ruleTestInput: ruleTestInput{Destination: "vault.corp.internal.test", Network: "TCP", Port: "443"}},
			{ruleTestInput: ruleTestInput{Destination: "module-blocked.e2e.test", Network: "TCP", Port: "443"}},
			{ruleTestInput: ruleTestInput{Destination: "ip-target.example.org", Network: "TCP", Port: "443"}},
			{ruleTestInput: ruleTestInput{Destination: "unmatched.example.org", Network: "TCP", Port: "443"}},
		},
		ResolvedIPs: []string{"", "", "198.51.100.42", ""},
	})

	runSim := func(yamlText string) []ruleTestResult {
		t.Helper()
		raw, err := RunRuleTests(yamlText, catalogJSON, simBatch)
		if err != nil {
			t.Fatalf("RunRuleTests: %v", err)
		}
		var out []ruleTestResult
		if err := json.Unmarshal(raw, &out); err != nil {
			t.Fatalf("decode RunRuleTests: %v", err)
		}
		return out
	}

	before := runSim(finalProfile)
	if len(before) != 4 {
		t.Fatalf("expected 4 rule test results, got %d", len(before))
	}
	if before[0].Policy != "Proxy" || before[0].Match == nil || before[0].Match.Scope != "internal" {
		t.Fatalf("case 0 (sub-rule) mismatch: %+v", before[0])
	}
	if !slices.ContainsFunc(before[0].Trace, func(s ruleTestStep) bool { return s.Reason == "enter" }) {
		t.Fatalf("case 0 trace missing sub-rule enter step: %+v", before[0].Trace)
	}
	if before[1].Policy != "REJECT" || before[1].Match == nil || !before[1].Match.Module {
		t.Fatalf("case 1 (module rule) mismatch: %+v", before[1])
	}
	if before[2].Policy != "Backup" || before[2].Address != "198.51.100.42" {
		t.Fatalf("case 2 (resolved IP rule-set) mismatch: %+v", before[2])
	}
	if before[3].Policy != "Proxy" {
		t.Fatalf("case 3 (MATCH fallback) mismatch: %+v", before[3])
	}

	// Inspect matched sub-rule location, splice its target from Proxy -> Backup, and verify comparison.
	m := before[0].Match
	locJSON, err := ReadRuleLocation(finalProfile, m.Scope, m.Position, m.Line, m.Text)
	if err != nil {
		t.Fatalf("ReadRuleLocation: %v", err)
	}
	var loc struct {
		Policy  string   `json:"policy"`
		Choices []string `json:"choices"`
	}
	if err := json.Unmarshal(locJSON, &loc); err != nil {
		t.Fatalf("decode ReadRuleLocation: %v", err)
	}
	if loc.Policy != "Proxy" || !slices.Contains(loc.Choices, "Backup") || !slices.Contains(loc.Choices, "Edge-VLESS") {
		t.Fatalf("unexpected rule location choices: %+v", loc)
	}

	patchedProfile, err := PatchRulePolicy(finalProfile, m.Scope, m.Position, m.Line, m.Text, "Backup")
	if err != nil {
		t.Fatalf("PatchRulePolicy: %v", err)
	}
	if !strings.Contains(patchedProfile, "# Base profile comment") {
		t.Fatal("PatchRulePolicy lost base comment")
	}
	if err := Validate([]byte(patchedProfile)); err != nil {
		t.Fatalf("Validate(patchedProfile): %v", err)
	}

	after := runSim(patchedProfile)
	if after[0].Policy != "Backup" {
		t.Fatalf("expected patched sub-rule policy Backup, got %+v", after[0])
	}
	if after[1].Policy != before[1].Policy || after[2].Policy != before[2].Policy || after[3].Policy != before[3].Policy {
		t.Fatalf("unrelated rule test results changed: before=%+v after=%+v", before, after)
	}
}

func TestE2EProfileMergeRefusalsAndDiagnostics(t *testing.T) {
	// Merging two enabled MITM profiles where one has active rules and the other
	// broadens interception ports must be rejected with IsMergeRuleScopeError.
	p1 := `mitm:
  enable: true
  domain: [only.e2e.test]
  ports: [443]
  rules:
    - url: '.*'
      action: reject-dict
rules: [MATCH,DIRECT]
`
	p2 := `mitm:
  enable: true
  domain: [only.e2e.test]
  ports: [443, 8443]
rules: [MATCH,DIRECT]
`
	input, _ := json.Marshal([]string{p1, p2})
	if _, err := MergeProfiles(input); !IsMergeRuleScopeError(err) {
		t.Fatalf("expected IsMergeRuleScopeError, got %v", err)
	}

	// Profile doctor reports missing targets, missing providers, duplicate names, and invalid route mode.
	broken := `proxycat-ios-route-mode: profile
proxies:
  - {name: Dup, type: direct}
  - {name: Dup, type: direct}
proxy-groups:
  - {name: G, type: select, proxies: [GhostNode], use: [MissingProv]}
rules:
  - RULE-SET,NoSuchRuleSet,G
  - MATCH,DIRECT
`
	diagRaw, err := DiagnoseProfile(broken, nil)
	if err != nil {
		t.Fatalf("DiagnoseProfile(broken): %v", err)
	}
	var findings []doctorFinding
	if err := json.Unmarshal(diagRaw, &findings); err != nil {
		t.Fatalf("decode findings: %v", err)
	}
	codes := make(map[string]bool, len(findings))
	for _, f := range findings {
		codes[f.Code] = true
	}
	for _, want := range []string{"duplicateName", "missingTarget", "missingProvider", "invalidRoutes"} {
		if !codes[want] {
			t.Errorf("expected doctor code %q in %+v", want, findings)
		}
	}

	// Validate rejects malformed proxy-group regex filters cleanly without panicking.
	badRegex := `proxy-groups:
  - {name: BadFilter, type: select, proxies: [DIRECT], filter: "[unclosed"}
rules: [MATCH,DIRECT]
`
	if err := Validate([]byte(badRegex)); err == nil {
		t.Fatal("Validate accepted malformed proxy-group regex filter")
	}
}
