package libmihomo

import (
	"encoding/json"
	"reflect"
	"strings"
	"testing"
)

func TestMitmEditorLosslessConcurrentEdit(t *testing.T) {
	const original = "# head\r\nmitm:\r\n  enable: false # toggle\r\n  ports: [80, 443]\r\n  rules:\r\n    - {url: a, action: novel, extra: xyz}\r\n  future: &custom |\r\n    arbitrary: text\r\nother: *custom"
	latest := strings.Replace(original, "arbitrary: text", "changed concurrently", 1)
	got, err := PatchMitmEditorConfig(original, latest, []byte(`{"ports":[8443]}`))
	if err != nil {
		t.Fatal(err)
	}
	want := strings.Replace(latest, "ports: [80, 443]", "ports:\r\n    - 8443", 1)
	if got != want {
		t.Fatalf("got %q, want %q", got, want)
	}
	data, err := ReadMitmEditorConfig(got)
	if err != nil {
		t.Fatal(err)
	}
	var projection struct {
		Present            bool
		UnrepresentedRules int
		Ports              []int
		Rules              []any
	}
	if err := json.Unmarshal(data, &projection); err != nil {
		t.Fatal(err)
	}
	if !projection.Present || projection.UnrepresentedRules != 1 || len(projection.Rules) != 0 || !reflect.DeepEqual(projection.Ports, []int{8443}) {
		t.Fatalf("projection %s", data)
	}
}

func TestMitmEditorConflict(t *testing.T) {
	base := "mitm:\n  ports: [80]\n"
	latest := "mitm:\n  ports: [80,443]\n"
	if _, err := PatchMitmEditorConfig(base, latest, []byte(`{"ports":[8443]}`)); err == nil || !strings.Contains(err.Error(), "mitm.ports") || !strings.Contains(err.Error(), "line 2") {
		t.Fatalf("expected field conflict, got %v", err)
	}
}

func TestMitmEditorUnsafeForms(t *testing.T) {
	for _, tc := range []struct{ source, patch string }{
		{"mitm:\n  rules:\n    - {url: 'a', action: 'future'}\n", `{"rules":[]}`},
		{"mitm:\n  rules:\n    - {url: a, action: reject, extra: keep}\n", `{"rules":[]}`},
		{"mitm:\n  rules:\n    - {url: a, action: response-body, old: '', new: x}\n", `{"rules":[]}`},
		{"mitm:\n  rules:\n    - {url: a, action: request-js, old: pattern, script: code}\n", `{"rules":[]}`},
		{"mitm:\n  rules:\n    - {url: a, action: response-js, new: value, script: code}\n", `{"rules":[]}`},
		{"mitm:\n  rules:\n    - {url: a, action: response-body, new: x, script: code}\n", `{"rules":[]}`},
		{"mitm:\n  rules:\n    - url: a\n      action: request-js\n      script: | # keep\n        return message\n", `{"rules":[]}`},
		{"mitm:\n  rules:\n    - url: a\n      action: request-js\n      script: &saved |\n        return message\nother: *saved\n", `{"rules":[]}`},
		{"mitm:\n  ports: &a [80]\nother: *a\n", `{"ports":[]}`},
		{"defaults: &d {ports: [80]}\nmitm:\n  <<: *d\n", `{"ports":[]}`},
		{"defaults: &d {mitm: {ports: [80]}}\n<<: *d\n", `{"ports":[]}`},
		{"mitm: {ports: [80]}\n", `{"ports":[]}`},
		{"mitm:\n  ports:\n    - 80 # keep\n", `{"ports":[]}`},
		{"mitm:\n  ports: [80]\n  ports: [443]\n", `{"ports":[]}`},
		{"mitm:\n  ports: [80]\n---\nmitm: {}\n", `{"ports":[]}`},
	} {
		if _, err := PatchMitmEditorConfig(tc.source, tc.source, []byte(tc.patch)); err == nil || !strings.Contains(err.Error(), "line ") {
			t.Errorf("expected location for %q, got %v", tc.source, err)
		}
	}
}

func TestMitmEditorInsertAndRoundTrip(t *testing.T) {
	for _, source := range []string{"", "mode: rule", "# comment\n", "---\nmode: rule\n...\n", "mitm:\n    future: 1\n", "mitm: # header"} {
		patch := `{"enable":true,"domain":["*.a, b","x\n# y"],"ports":[80,443],"encrypted-sni-policy":"mitm","rules":[{"url":"a:b","action":"302","new":"https://x"}]}`
		got, err := PatchMitmEditorConfig(source, source, []byte(patch))
		if err != nil {
			t.Fatalf("%q: %v", source, err)
		}
		projection, err := ReadMitmEditorConfig(got)
		if err != nil {
			t.Fatal(err)
		}
		var observed, want map[string]any
		if err := json.Unmarshal(projection, &observed); err != nil {
			t.Fatal(err)
		}
		if err := json.Unmarshal([]byte(patch), &want); err != nil {
			t.Fatal(err)
		}
		for k, v := range want {
			if !reflect.DeepEqual(v, observed[k]) {
				t.Errorf("%q %s: %v != %v", source, k, observed[k], v)
			}
		}
	}
}

func TestMitmEditorMissingBlockDefaults(t *testing.T) {
	for _, tc := range []struct {
		source  string
		present bool
		n       int
	}{{"mode: rule", false, 2}, {"mitm:\n  enable: false", true, 0}} {
		data, err := ReadMitmEditorConfig(tc.source)
		if err != nil {
			t.Fatal(err)
		}
		var p struct {
			Present bool
			Ports   []int
		}
		if err := json.Unmarshal(data, &p); err != nil || p.Present != tc.present || len(p.Ports) != tc.n {
			t.Errorf("unexpected projection %s (%v)", data, err)
		}
	}
}

func TestMitmEditorTogglePreservesInlineComment(t *testing.T) {
	const source = "mitm:\n  enable: false  # temporary #443\n  ports: [80]"
	got, err := PatchMitmEditorConfig(source, source, []byte(`{"enable":true}`))
	if err != nil || got != strings.Replace(source, "false", "true", 1) {
		t.Fatalf("toggle = %q, %v", got, err)
	}
}

func TestMitmEditorCanEditMultilineReplacementAgain(t *testing.T) {
	const source = "mitm:\n  enable: false"
	updated, err := PatchMitmEditorConfig(source, source, []byte(`{"rules":[{"url":"foo","action":"request-body","new":"a\n# b"}]}`))
	if err != nil {
		t.Fatal(err)
	}
	if _, err = PatchMitmEditorConfig(updated, updated, []byte(`{"rules":[]}`)); err != nil {
		t.Fatal(err)
	}
}

func TestMitmEditorLiteralScriptRoundTrip(t *testing.T) {
	const suffix = "  ports: [80, 443] # keep\nother: untouched\n"
	const source = "mitm:\n  rules:\n    - url: example\n      action: request-js\n      script: |\n        const label = `line one\n        # line two`\n        return message\n" + suffix
	const patch = `{"rules":[{"url":"example","action":"response-js","script":"message.body = 'updated'\nreturn message"}]}`
	check := func(source, action, script string) {
		t.Helper()
		data, err := ReadMitmEditorConfig(source)
		if err != nil {
			t.Fatal(err)
		}
		var config struct {
			Rules               []struct{ Action, Script string }
			RulesReadOnlyReason string
		}
		if err := json.Unmarshal(data, &config); err != nil {
			t.Fatal(err)
		}
		if config.RulesReadOnlyReason != "" || len(config.Rules) != 1 || config.Rules[0].Action != action || config.Rules[0].Script != script {
			t.Fatalf("unexpected projection: %s", data)
		}
	}
	check(source, "request-js", "const label = `line one\n# line two`\nreturn message\n")
	updated, err := PatchMitmEditorConfig(source, source, []byte(patch))
	if err != nil {
		t.Fatal(err)
	}
	check(updated, "response-js", "message.body = 'updated'\nreturn message")
	updated, err = PatchMitmEditorConfig(updated, updated, []byte(`{"rules":[{"url":"example","action":"response-js-binary","script":"function rewrite(m) { return m }"}]}`))
	if err != nil {
		t.Fatal(err)
	}
	check(updated, "response-js-binary", "function rewrite(m) { return m }")
	if !strings.HasSuffix(updated, suffix) {
		t.Fatalf("changed adjacent fields: %s", updated)
	}
}

func TestMitmEditorBinaryRequestNetworkHosts(t *testing.T) {
	const patch = `{"rules":[{"url":"example","action":"request-js-binary","script":"function rewrite(m) { return m }","network-hosts":["api.example.test"]}]}`
	updated, err := PatchMitmEditorConfig("mitm:\n", "mitm:\n", []byte(patch))
	if err != nil {
		t.Fatal(err)
	}
	data, err := ReadMitmEditorConfig(updated)
	if err != nil || !strings.Contains(string(data), `"network-hosts":["api.example.test"]`) ||
		!strings.Contains(string(data), `"action":"request-js-binary"`) {
		t.Fatalf("read back edited rule: %s, %v", data, err)
	}
}

func TestMitmEditorConflictOnlyForFieldContent(t *testing.T) {
	const source = "mitm:\n  ports: [80]"
	latest := source + "\nmode: rule"
	if _, err := PatchMitmEditorConfig(source, latest, []byte(`{"ports":[443]}`)); err != nil {
		t.Fatal(err)
	}
}

func TestMitmEditorRejectsUnrepresentableField(t *testing.T) {
	for _, line := range []string{"ports: [null, 443]", "ports: [65537]", "ports: {unexpected: true}"} {
		src := "mitm:\n  " + line
		if _, err := PatchMitmEditorConfig(src, src, []byte(`{"ports":[80]}`)); err == nil || !strings.Contains(err.Error(), "line 2") {
			t.Errorf("%s: %v", line, err)
		}
	}
}

func TestMitmEditorLiteralSpacePattern(t *testing.T) {
	const source = "mitm:\n  rules:\n    - {url: foo, action: response-body, old: ' ', new: '-'}\n"
	const patch = `{"rules":[{"url":"foo","action":"response-body","old":" ","new":"_"}]}`
	updated, err := PatchMitmEditorConfig(source, source, []byte(patch))
	if err != nil {
		t.Fatal(err)
	}
	data, err := ReadMitmEditorConfig(updated)
	if err != nil {
		t.Fatal(err)
	}
	var projection editorConfig
	if err := json.Unmarshal(data, &projection); err != nil {
		t.Fatal(err)
	}
	if projection.UnrepresentedRules != 0 || len(projection.Rules) != 1 || projection.Rules[0].Old != " " || projection.Rules[0].New != "_" {
		t.Fatalf("unexpected rules after edit: %s", data)
	}
}

func TestMitmEditorRulesEditabilityOnLoad(t *testing.T) {
	for _, tc := range []struct {
		name, rules string
		readOnly    bool
	}{
		{"plain", "    - url: example\n      action: reject\n", false},
		{"comment", "    - url: example # keep me\n      action: reject\n", true},
		{"literal", "    - url: example\n      action: response-body\n      new: |\n        literal\n", true},
	} {
		t.Run(tc.name, func(t *testing.T) {
			source := "mitm:\n  ports: [80]\n  rules:\n" + tc.rules
			data, err := ReadMitmEditorConfig(source)
			if err != nil {
				t.Fatal(err)
			}
			var result struct {
				Rules               []editorRule
				RulesReadOnlyReason string
			}
			if err = json.Unmarshal(data, &result); err != nil {
				t.Fatal(err)
			}
			if len(result.Rules) != 1 {
				t.Fatalf("expected visible rule in %s", data)
			}
			reason := result.RulesReadOnlyReason
			_, err = PatchMitmEditorConfig(source, source, []byte(`{"rules":[]}`))
			if tc.readOnly {
				if err == nil || reason != err.Error() || !strings.Contains(reason, "mitm.rules (line ") {
					t.Fatalf("read-only reason = %q, patch error = %v", reason, err)
				}
			} else if err != nil || reason != "" {
				t.Fatalf("ordinary rule marked read-only: %s, %v", data, err)
			}
			updated, err := PatchMitmEditorConfig(source, source, []byte(`{"ports":[443]}`))
			if err != nil || !strings.HasSuffix(updated, "  rules:\n"+tc.rules) {
				t.Fatalf("port edit = %q, %v", updated, err)
			}
		})
	}
}

func TestMitmEditorUnsupportedRootOnLoad(t *testing.T) {
	for _, source := range []string{"{mitm: {ports: [80]}}", "mitm: &shared\n  ports: [80]"} {
		if _, err := ReadMitmEditorConfig(source); err == nil || !strings.Contains(err.Error(), "line 1") {
			t.Fatalf("load %q: %v", source, err)
		}
	}
}

func TestMitmEditorRuleMetadata(t *testing.T) {
	const suffix = "  # Adjacent YAML\n  ports: [443]\n"
	for _, tc := range []struct{ header, description string }{
		{"|-", "first line\n# second line"},
		{">-", "first line # second line"},
	} {
		source := "mitm:\n  rules:\n    - url: legacy\n    - url: paused\n      author: '测试: 作者'\n      enabled: false\n      description: " + tc.header + "\n        first line\n        # second line\n" + suffix
		data, err := ReadMitmEditorConfig(source)
		if err != nil {
			t.Fatal(err)
		}
		var view struct {
			Rules               []map[string]any
			RulesReadOnlyReason string
		}
		if err := json.Unmarshal(data, &view); err != nil {
			t.Fatal(err)
		}
		if view.RulesReadOnlyReason != "" || len(view.Rules) != 2 {
			t.Fatalf("metadata must be editable: %s", data)
		}
		if _, explicit := view.Rules[0]["enabled"]; explicit {
			t.Fatalf("legacy rule gained enabled: %s", data)
		}
		meta := view.Rules[1]
		if meta["enabled"] != false || meta["author"] != "测试: 作者" || meta["description"] != tc.description {
			t.Fatalf("wrong projection: %s", data)
		}
		meta["enabled"] = true
		patch, err := json.Marshal(map[string]any{"rules": view.Rules})
		if err != nil {
			t.Fatal(err)
		}
		updated, err := PatchMitmEditorConfig(source, source, patch)
		if err != nil {
			t.Fatal(err)
		}
		if !strings.HasSuffix(updated, suffix) || strings.Count(updated, "enabled:") != 1 || !strings.Contains(updated, "enabled: true") {
			t.Fatalf("invalid patched YAML: %s", updated)
		}
		roundTrip, err := ReadMitmEditorConfig(updated)
		if err != nil {
			t.Fatal(err)
		}
		var actual struct{ Rules []map[string]any }
		if err := json.Unmarshal(roundTrip, &actual); err != nil || !reflect.DeepEqual(actual.Rules, view.Rules) {
			t.Fatalf("round-trip projection: %s (%v)", roundTrip, err)
		}
	}
}

func TestMitmEditorProtectsInvalidRuleMetadata(t *testing.T) {
	for _, field := range []string{"enabled: 'false'", "enabled: 0", "author: [one, two]", "description: true"} {
		source := "mitm:\n  rules:\n    - url: example\n      " + field + "\n"
		if _, err := PatchMitmEditorConfig(source, source, []byte(`{"rules":[]}`)); err == nil {
			t.Fatalf("allowed a lossy edit of %s", field)
		}
	}
}
