package libmihomo

import (
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/metacubex/mihomo/config"
	C "github.com/metacubex/mihomo/constant"
)

const sampleModule = `
name: Example
parameters:
  - {key: message, title: Message, default: Test, kind: text}
  - {key: mode, choices: [red, blue], kind: choice, default: blue}
mitm:
  enable: true
  domain: [example.test]
  ports: [443]
  rules:
    - url: '^https://example[.]test/'
      action: local-response
      new: '{{message}}: {{mode}}'
  jobs:
    - name: Run
      script: 'function run(event) { return "ok" }'
      network-hosts: [untrusted.test]
`

func TestModuleParametersAndGrants(t *testing.T) {
	in := moduleInput{Source: sampleModule, AutoQUIC: true, Values: map[string]string{"message": "x'\nports: [80]"}}
	output, scopes, err := compileModule(in)
	if err != nil || output.Name != "Example" || len(scopes) != 1 {
		t.Fatalf("compile: %+v %v", output, err)
	}
	m := scopes[0]
	if !m.AutoQUICFallback || len(m.Ports) != 1 || m.Ports[0] != 443 || m.Rules[0].New != "x'\nports: [80]: blue" {
		t.Fatalf("rewritten YAML: %+v", m)
	}
	if len(m.Jobs[0].NetworkHosts) != 0 {
		t.Fatal("remote module granted itself network access")
	}
	in.Values["mode"] = "invalid"
	if _, _, err := compileModule(in); err == nil {
		t.Fatal("invalid parameter choice accepted")
	}
}

func TestModuleExample(t *testing.T) {
	source, err := os.ReadFile("../docs/examples/mitm-module.yaml")
	if err != nil {
		t.Fatal(err)
	}
	for _, value := range []string{"true", "false"} {
		input := moduleInput{Source: string(source), Values: map[string]string{"showReply": value}}
		_, scopes, err := compileModule(input)
		if err != nil {
			t.Fatal(err)
		}
		if err := new(config.Config).ApplyMitmModules(scopes); err != nil {
			t.Fatal(err)
		}
		rule := scopes[0].Rules[0]
		if rule.Enabled == nil || *rule.Enabled != (value == "true") || rule.New != "Hello (green)" {
			t.Fatalf("wrong parameter substitution: %+v", rule)
		}
	}
}

func TestModuleCatalogOverlay(t *testing.T) {
	path := filepath.Join(t.TempDir(), "modules.json")
	write := func(input []moduleInput) {
		b, err := json.Marshal(input)
		if err != nil {
			t.Fatal(err)
		}
		if err = os.WriteFile(path, b, 0600); err != nil {
			t.Fatal(err)
		}
	}
	one := moduleInput{ID: "one", Enabled: true, Source: sampleModule}
	write([]moduleInput{{ID: "two", Source: "garbage"}, one})
	scopes, err := loadModuleCatalog(path, &config.RawConfig{}, 0)
	if err != nil || len(scopes) != 1 {
		t.Fatalf("catalog: %v, %v", scopes, err)
	}
	cfg := &config.Config{Mitm: &C.MitmConfig{Enable: false, Ports: []uint16{80}}}
	if err := cfg.ApplyMitmModules(scopes); err != nil {
		t.Fatal(err)
	}
	if !cfg.Mitm.Enable || len(cfg.Mitm.Layers) != 1 || cfg.Mitm.ShouldHandle(80) || len(cfg.ScriptJobs) != 1 {
		t.Fatalf("unexpected MITM config: %+v", cfg.Mitm)
	}
	write([]moduleInput{one, {ID: "two", Enabled: true, Source: "garbage"}})
	if scopes, err := loadModuleCatalog(path, &config.RawConfig{}, 0); err == nil || len(scopes) > 0 {
		t.Fatal("partial catalog applied")
	}
	one.Enabled = false
	write([]moduleInput{one})
	if scopes, err := loadModuleCatalog(path, &config.RawConfig{}, 0); err != nil || len(scopes) != 0 {
		t.Fatal("disabled module still active")
	}
}

func TestModuleCatalogRequiresOneBoundedArray(t *testing.T) {
	path := filepath.Join(t.TempDir(), "modules.json")
	load := func(data string) error {
		t.Helper()
		if err := os.WriteFile(path, []byte(data), 0600); err != nil {
			t.Fatal(err)
		}
		_, err := loadModuleCatalog(path, new(config.RawConfig), 0)
		return err
	}
	for _, input := range []string{"", "null", "{}", "[{}", "[{},]", "[{}] []", "[{}] garbage"} {
		if load(input) == nil {
			t.Errorf("accepted invalid catalog %q", input)
		}
	}
	atLimit := "[]" + strings.Repeat(" ", maxModuleCatalog-2)
	if err := load(atLimit); err != nil {
		t.Fatalf("valid catalog at size limit: %v", err)
	}
	if load(atLimit+" ") == nil {
		t.Fatal("accepted oversized catalog with trailing whitespace")
	}
}

func TestModuleBridgeRejectsUnboundedScopes(t *testing.T) {
	for _, source := range []string{
		"mitm: {ports: [443], rules: [{url: '.*', action: reject}]}",
		"mitm: {domain: [example.test], ports: [443], rules: [{url: '(', action: reject}]}",
		"mitm: {}",
	} {
		data, _ := json.Marshal(moduleInput{Source: source})
		var result moduleOutput
		if err := json.Unmarshal([]byte(CompileModule(string(data))), &result); err != nil || result.Error == "" {
			t.Fatalf("invalid source accepted: %q, %v", source, err)
		}
	}
}
