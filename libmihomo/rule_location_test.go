package libmihomo

import (
	"strings"
	"testing"
)

func TestRuleLocationPatch(t *testing.T) {
	for _, tc := range []struct{ source, old, new, want string }{
		{"MATCH,DIRECT", "MATCH,DIRECT", "REJECT", "MATCH,REJECT"},
		{"'IP-CIDR,10.0.0.0/8, DIRECT ,no-resolve'", "IP-CIDR,10.0.0.0/8, DIRECT ,no-resolve", "Cat's", "'IP-CIDR,10.0.0.0/8, Cat''s ,no-resolve'"},
		{`"AND,((DOMAIN,DIRECT),(NETWORK,TCP)),DIRECT"`, "AND,((DOMAIN,DIRECT),(NETWORK,TCP)),DIRECT", `猫"组`, `"AND,((DOMAIN,DIRECT),(NETWORK,TCP)),猫\"组"`},
		{"DOMAIN-REGEX,a{1,2},DIRECT", "DOMAIN-REGEX,a{1,2},DIRECT", "代理", "DOMAIN-REGEX,a{1,2},代理"},
	} {
		prefix := "# 🐈\r\nother:\r\n  rules: []\r\nrules:\r\n  # rule\r\n  - "
		suffix := "  # DIRECT\r\n  - MATCH,DIRECT\r\nmode: rule"
		source := prefix + tc.source + suffix
		lines := ruleTestLines(source)[""]
		if len(lines) != 2 || lines[0] != 6 || lines[1] != 7 {
			t.Fatal(lines)
		}
		if _, err := ReadRuleLocation(source, "", 1, lines[0], tc.old); err != nil {
			t.Fatal(err)
		}
		got, err := PatchRulePolicy(source, "", 1, lines[0], tc.old, tc.new)
		if err != nil || got != prefix+tc.want+suffix {
			t.Fatalf("%q: %v", got, err)
		}
	}
}

func TestRuleLocationFlow(t *testing.T) {
	source := "rules: ['DOMAIN,猫,DIRECT', 'MATCH,DIRECT'] # keep"
	lines := ruleTestLines(source)[""]
	got, err := PatchRulePolicy(source, "", 2, lines[1], "MATCH,DIRECT", "REJECT")
	if err != nil || got != strings.Replace(source, "MATCH,DIRECT", "MATCH,REJECT", 1) {
		t.Fatal(got, err)
	}
}

func TestRuleLocationUnsafe(t *testing.T) {
	for _, source := range []string{
		"rules: &shared\n  - MATCH,DIRECT\nother: *shared",
		"rules:\n  - &r MATCH,DIRECT\n  - *r",
		"rules:\n  - >-\n    MATCH,DIRECT",
		"rules:\n  - MATCH,DIRECT\n---\nrules: []",
		"rules:\n  - MATCH,DIRECT\nrules: []",
		"rules:\n  - MATCH,REJECT",
		"rules:\n\n  - MATCH,DIRECT",
	} {
		if _, err := PatchRulePolicy(source, "", 1, 2, "MATCH,DIRECT", "REJECT"); err == nil {
			t.Fatal(source)
		}
	}
	for _, target := range []string{"", "a # comment", "a: b", "a,b", "a\nother: x", " REJECT"} {
		if _, err := PatchRulePolicy("rules:\n- MATCH,DIRECT", "", 1, 2, "MATCH,DIRECT", target); err == nil {
			t.Fatal(target)
		}
	}
}

func TestRuleLocationNamedSection(t *testing.T) {
	source := "rules: ['SUB-RULE,(DOMAIN,one.example),work']\nsub-rules:\n  work:\n    - MATCH,DIRECT # preserve\n  other: ['MATCH,DIRECT']"
	patched, err := PatchRulePolicy(source, "work", 1, 4, "MATCH,DIRECT", "REJECT")
	if err != nil || patched != strings.Replace(source, "MATCH,DIRECT", "MATCH,REJECT", 1) {
		t.Fatal(patched, err)
	}
	if _, err = PatchRulePolicy(source, "other", 1, 4, "MATCH,DIRECT", "REJECT"); err == nil {
		t.Fatal("accepted stale section")
	}
}
