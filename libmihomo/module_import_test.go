package libmihomo

import (
	"encoding/base64"
	"encoding/json"
	"slices"
	"strings"
	"testing"

	"go.yaml.in/yaml/v3"
)

type importedBlock struct {
	Domain  []string
	Exclude []string `yaml:"exclude-domain"`
	Ports   []int
	Rules   []struct {
		Action, URL, Old, New, Script string
		Status                        int
		Headers                       map[string]string
		NetworkHosts                  []string `yaml:"network-hosts"`
	}
	Jobs []struct{ Name, Cron, Script string }
}

func importedModuleForTest(t *testing.T, input moduleInput) (moduleOutput, importedBlock, importedBlock) {
	t.Helper()
	raw, err := json.Marshal(input)
	if err != nil {
		t.Fatal(err)
	}
	var out moduleOutput
	if err := json.Unmarshal([]byte(CompileModule(string(raw))), &out); err != nil || out.Error != "" {
		t.Fatalf("compile module: %v, %+v", err, out)
	}
	var blocks map[string]importedBlock
	if err := yaml.Unmarshal([]byte(out.YAML), &blocks); err != nil {
		t.Fatal(err)
	}
	return out, blocks["mitm"], blocks["mitm-http"]
}

func TestImportCommentsAndScriptOnlyPreview(t *testing.T) {
	input := moduleInput{Source: `[MITM]
hostname = example.test # ignore.test
[Script]
Demo = type=http-response, pattern=^https://example\.test/[0-9]{1,3}$, script-path=https://cdn.test/demo.js, argument="red,blue" // comment
`}
	out, _, _ := importedModuleForTest(t, input)
	if len(out.Warnings) != 0 || !slices.Equal(out.ScriptURLs, []string{"https://cdn.test/demo.js"}) {
		t.Fatalf("preview: %+v", out)
	}
	input.Scripts = map[string]string{"https://cdn.test/demo.js": "$done({})"}
	out, tls, _ := importedModuleForTest(t, input)
	if !slices.Equal(tls.Domain, []string{"example.test"}) || len(tls.Rules) != 1 || !strings.Contains(tls.Rules[0].Script, `"argument":"red,blue"`) {
		t.Fatalf("compiled: %+v", out)
	}
}

func TestImportSimpleResponseAndHeaderRewrite(t *testing.T) {
	raw := "HTTP/1.1 202 Accepted\r\nContent-Type: text/plain\r\nContent-Length: 3\r\n\r\nyes"
	out, tls, _ := importedModuleForTest(t, moduleInput{Source: "hostname = api.test\n^https://api.test/first url simple-response " + base64.StdEncoding.EncodeToString([]byte(raw)) +
		"\n^https://api.test/second url response-header \"X-A: (.+)\" \"X-B: $1\""})
	if len(out.Warnings) != 0 || len(tls.Rules) != 2 || tls.Rules[0].Status != 202 || tls.Rules[0].Headers["Content-Type"] != "text/plain" || tls.Rules[0].New != "yes" ||
		tls.Rules[1].Action != "response-header" || tls.Rules[1].New != "X-B: $1" {
		t.Fatalf("%+v", out)
	}
}

func TestImportLimitedScopeAndIndependentJobs(t *testing.T) {
	out, tls, plain := importedModuleForTest(t, moduleInput{Source: `[General]
force-http-engine-hosts = api.test
[URL Rewrite]
^http://api.test/ - reject-dict
[Script]
Check = type=generic, script-path=https://assets.test/check.js
`, Scripts: map[string]string{"https://assets.test/check.js": "$done({})"}})
	if len(tls.Rules) > 0 || len(tls.Ports) > 0 || len(tls.Jobs) != 1 || len(plain.Rules) != 1 || !slices.Equal(plain.Ports, []int{80}) {
		t.Fatalf("%+v", out)
	}
}

func TestImportTaskSnippets(t *testing.T) {
	const address = "https://assets.test/task.js"
	for _, tc := range []struct{ src, family, name string }{
		{"[Script]\ncron=type=cron,cronexp=\"0 9 * * *\",script-path=" + address, "Surge", "cron"},
		{"0 9 * * * " + address + ", tag=Morning", "Quantumult X", "Morning"},
		{"event-interaction " + address + ", tag=Manual", "Quantumult X", "Manual"},
	} {
		out, tls, _ := importedModuleForTest(t, moduleInput{Source: tc.src, Scripts: map[string]string{address: "$done({})"}})
		if out.Format != tc.family || len(tls.Jobs) != 1 || tls.Jobs[0].Name != tc.name {
			t.Fatalf("task snippet: %+v", out)
		}
	}
}

func TestImportDoesNotInterpretUnsupportedHeaderAsBody(t *testing.T) {
	out, tls, _ := importedModuleForTest(t, moduleInput{Source: "[MITM]\nhostname = example.test\n[Header Rewrite]\nhttp-response ^https://example.test/ header-add Foo\n[URL Rewrite]\n^https://example.test/ - reject"})
	if len(tls.Rules) != 1 || tls.Rules[0].Action != "reject" || len(out.Warnings) != 1 {
		t.Fatalf("%+v", out)
	}
}

func TestImportSurgeModule(t *testing.T) {
	out, tls, plain := importedModuleForTest(t, moduleInput{Values: map[string]string{"origin": "api.test"}, Source: `#!name=Demo
#!desc=Sample module
#!arguments=origin:sample.test,enabled:true
[General]
force-http-engine-hosts = %INSERT% plain.test
[MITM]
hostname = %APPEND% {{{origin}}}, *.example.test, -skip.example.test
[URL Rewrite]
^https://api\.test/ads - reject-200
^https://api\.test/v1/(.*) https://api.test/v2/$1 302
^https://api\.test/v2/(.*) https://api.test/v3/$1 header
[Map Local]
^https://api\.test/demo data-type=json, data="{\"test\":1,\"ok\":true}", status-code=201, header="X-Test: 1"
[Body Rewrite]
http-response-jq ^https://api\.test/list 'del(.banner) | .ok = true'
[Rule]
FINAL,DIRECT
`})
	if out.Format != "Surge" || out.Name != "Demo" || out.Description != "Sample module" || len(out.Parameters) != 2 || out.Parameters[1].Kind != "toggle" || len(out.Warnings) != 1 {
		t.Fatalf("metadata: %+v", out)
	}
	if !slices.Equal(tls.Domain, []string{"api.test", "*.example.test"}) || !slices.Equal(tls.Exclude, []string{"skip.example.test"}) || !slices.Equal(tls.Ports, []int{443}) ||
		!slices.Equal(plain.Domain, []string{"plain.test"}) || !slices.Equal(plain.Ports, []int{80}) {
		t.Fatalf("scopes: %s", out.YAML)
	}
	if len(tls.Rules) != 5 || tls.Rules[0].Action != "reject-200" || tls.Rules[1].New != "https://api.test/v2/$1" || tls.Rules[2].Action != "transparent" ||
		tls.Rules[3].Action != "local-response" || tls.Rules[3].Status != 201 || tls.Rules[3].Headers["X-Test"] != "1" || tls.Rules[3].New != `{"test":1,"ok":true}` ||
		tls.Rules[4].Action != "response-json" || tls.Rules[4].New != "del(.banner) | .ok = true" {
		t.Fatal(out.YAML)
	}
}

func TestImportLoonModule(t *testing.T) {
	const url = "https://assets.test/script.js"
	in := moduleInput{URL: "https://assets.test/modules/demo.plugin", Values: map[string]string{"mode": "blue"}, Source: `[Argument]
mode = select, red, blue, tag=Color
[MITM]
hostname=example.test
[Rewrite]
^https://example\.test/x 307 https://example.test/${mode}
[Script]
http-response ^https://example\.test/y script-path=../script.js,requires-body=true,binary-mode=true,argument="{mode}",tag=Reply
cron "0 9 * * *" script-path=../script.js,tag=Daily
`}
	preview, _, _ := importedModuleForTest(t, in)
	if !slices.Equal(preview.ScriptURLs, []string{url}) {
		t.Fatalf("scripts: %+v", preview)
	}
	in.Scripts = map[string]string{url: `$done({});`}
	in.NetworkHosts = []string{"allowed.test"}
	out, tls, _ := importedModuleForTest(t, in)
	if out.Format != "Loon" || len(out.Warnings) != 0 || len(out.Parameters) != 1 || out.Parameters[0].Title != "Color" || out.Parameters[0].Kind != "choice" ||
		!slices.Equal(out.Parameters[0].Choices, []string{"red", "blue"}) || len(tls.Rules) != 2 || tls.Rules[0].New != "https://example.test/blue" || tls.Rules[1].Action != "response-js-binary" ||
		!strings.Contains(tls.Rules[1].Script, "blue") || !slices.Equal(tls.Rules[1].NetworkHosts, in.NetworkHosts) ||
		len(tls.Jobs) != 1 || tls.Jobs[0].Cron != "0 9 * * *" || tls.Jobs[0].Name != "Daily" {
		t.Fatalf("%+v", out)
	}
}

func TestImportQuantumultXModule(t *testing.T) {
	const script = "https://assets.test/a.js"
	out, tls, _ := importedModuleForTest(t, moduleInput{Scripts: map[string]string{script: `$done({});`}, Source: `hostname = api.test
^https://api\.test/a url reject-dict
^https://api\.test/b url jsonjq-response-body 'del(.ads)'
^https://api\.test/c url script-request-body https://assets.test/a.js
[task_local]
0 9 * * * https://assets.test/a.js, tag=Morning, enabled=true
0 8 * * * https://assets.test/disabled.js, tag=Disabled, enabled=false
`})
	if out.Format != "Quantumult X" || len(tls.Rules) != 3 || tls.Rules[1].Action != "response-json" || tls.Rules[2].Action != "request-js" ||
		len(tls.Rules[2].NetworkHosts) != 0 || len(tls.Jobs) != 1 || tls.Jobs[0].Name != "Morning" || !slices.Equal(out.ScriptURLs, []string{script}) {
		t.Fatalf("%+v", out)
	}
}

func TestImportStashModule(t *testing.T) {
	out, tls, _ := importedModuleForTest(t, moduleInput{Values: map[string]string{"site": "api.test"}, Source: `name: Stash example
arguments:
  site: origin.test
http:
  mitm:
    - '${args.site}'
  url-rewrite:
    - ^https://api\.test/ad - reject
  script:
    - name: embedded
      match: ^https://api\.test/data
      type: response
  mock:
    - match: ^https://api\.test/ok
      status-code: 201
      body: sample
script-providers:
  embedded:
    payload: '$done({})'
cron:
  script:
    - name: embedded
      cron: '30 8 * * *'
`})
	if out.Format != "Stash" || len(out.Warnings) > 0 || !slices.Equal(tls.Domain, []string{"api.test"}) || len(tls.Rules) != 3 ||
		tls.Rules[1].Action != "response-js" || tls.Rules[2].New != "sample" || len(tls.Jobs) != 1 || tls.Jobs[0].Cron != "30 8 * * *" {
		t.Fatalf("%+v", out)
	}
}

func TestImportRejectsUnscopedRulesAndUnsafeScripts(t *testing.T) {
	for _, hosts := range []string{"", "*", "-only.test", "*.com", "foo.test:0"} {
		_, err := parseExternalModule(moduleInput{Source: "[MITM]\nhostname=" + hosts + "\n[URL Rewrite]\n^https:// - reject"})
		if err == nil {
			t.Errorf("accepted unsafe scope %q", hosts)
		}
	}
	out, tls, _ := importedModuleForTest(t, moduleInput{Source: `[MITM]
hostname = example.test
[URL Rewrite]
^https://example\.test/ok - reject
[Script]
demo = type=http-request,pattern=^https://example\.test/,script-path=http://assets.test/a.js
`})
	if len(out.ScriptURLs) > 0 || len(tls.Rules) != 1 || len(out.Warnings) == 0 {
		t.Fatalf("%+v", out)
	}
}
