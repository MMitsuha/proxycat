package libmihomo

import (
	"context"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/metacubex/mihomo/component/scriptjob"
	"github.com/metacubex/mihomo/config"
)

func TestRepeatedLargeModuleScripts(t *testing.T) {
	const address = "https://assets.example.org/helper.js"
	body := "/*" + strings.Repeat("x", 380<<10) + "*/\n$done($argument)"
	var source strings.Builder
	source.WriteString("[MITM]\nhostname = api.example.org\n[Script]\n")
	for i := range 24 {
		fmt.Fprintf(&source, "row%d = type=http-response, pattern=^https://api.example.org/%d$, script-path=%s, argument=value%d\n", i, i, address, i%2)
	}
	fmt.Fprintf(&source, "job = type=generic, script-path=%s, argument=done\n", address)
	fmt.Fprintf(&source, "job2 = type=generic, script-path=%s, argument=second\n", address)
	input := moduleInput{ID: "fixture", Source: source.String(), Scripts: map[string]string{address: body}}
	out, scopes, err := compileModule(input)
	if err != nil {
		t.Fatal(err)
	}
	if len(out.ScriptURLs) != 1 || len(scopes) != 1 || len(scopes[0].Rules) != 24 || len(out.YAML) > 2*len(body)+32000 {
		t.Fatalf("unexpected expansion: %d bytes, %d urls, %d scopes", len(out.YAML), len(out.ScriptURLs), len(scopes))
	}
	cfg := new(config.Config)
	if err := cfg.ApplyMitmModules(scopes); err != nil {
		t.Fatal(err)
	}
	var registry scriptjob.Registry
	registry.Replace(cfg.ScriptJobs)
	defer registry.Replace(nil)
	if len(registry.List()) != 2 {
		t.Fatal("expected both jobs")
	}
	for i, info := range registry.List() {
		got, err := registry.Run(context.Background(), info.Name, info.ID, "")
		if err != nil || got != []string{"done", "second"}[i] {
			t.Fatalf("large script: %q %v", got, err)
		}
	}
	input.Scripts[address] = strings.Repeat("x", (2<<20)+1)
	if _, _, err := compileModule(input); err == nil {
		t.Fatal("accepted oversized script")
	}
}

func TestModuleScriptReferenceOwnership(t *testing.T) {
	const url = "https://assets.example.org/first.js"
	const copyURL = "https://assets.example.org/second.js"
	owner := moduleInput{ID: "owner", Scripts: map[string]string{url: "$done({})"}, NetworkHosts: []string{"private.example.org"}, AllowPolicy: true}
	other := moduleInput{ID: "borrower", Enabled: true, Source: "hostname = example.org\n^https://example.org/item url script-response-body " + copyURL, ScriptRefs: map[string]moduleScriptRef{copyURL: {0, url}}}
	path := filepath.Join(t.TempDir(), "modules.json")
	parse := func(records ...moduleInput) ([]config.RawMitm, error) {
		data, err := json.Marshal(records)
		if err != nil {
			t.Fatal(err)
		}
		if err = os.WriteFile(path, data, 0600); err != nil {
			t.Fatal(err)
		}
		return loadModuleCatalog(path, config.DefaultRawConfig(), 0)
	}
	scopes, err := parse(owner, other)
	if err != nil || len(scopes) != 1 || len(scopes[0].Rules) != 1 {
		t.Fatalf("references: %v %v", scopes, err)
	}
	if rule := scopes[0].Rules[0]; rule.ModuleID != "borrower" || len(rule.NetworkHosts) != 0 || scopes[0].PolicyModule != "" {
		t.Fatal("inherited owner permissions")
	}
	for _, ref := range []moduleScriptRef{{-1, url}, {0, "missing"}, {1, copyURL}, {2, url}} {
		other.ScriptRefs[copyURL] = ref
		if _, err := parse(owner, other, owner); err == nil {
			t.Errorf("bad reference accepted: %+v", ref)
		}
	}
	other.ScriptRefs[copyURL] = moduleScriptRef{0, url}
	other.ScriptRefs["indirect"] = moduleScriptRef{1, copyURL}
	if _, err := parse(owner, other); err == nil {
		t.Fatal("reference chain accepted")
	}
}
