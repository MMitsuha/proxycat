package libmihomo

import (
	"bytes"
	"encoding/json"
	"slices"
	"testing"

	"github.com/metacubex/mihomo/config"
)

// Reduced examples of public module syntax. All inputs, including the scripts
// and request samples, are local fixtures.
func TestRealWorldSurgeAndLoonMapLocal(t *testing.T) {
	for _, tc := range []struct {
		file, options, body string
	}{
		{"inline.sgmodule", `header="Content-Type: application/json|X-Mode: local" data-type=text data="{"items":[1,2],"message":"hello world"}" status-code=202`, `{"items":[1,2],"message":"hello world"}`},
		{"array.sgmodule", `data-type=json data="[{"name":"one \"two\" # 3"}]" header="X-Mode: local" status-code=202`, `[{"name":"one \"two\" # 3"}]`},
		{"comment.sgmodule", `data-type=json data="{"name":"room # 3"}" header="X-Mode: local" status-code=202 # note`, `{"name":"room # 3"}`},
		{"unquoted.sgmodule", `data-type=json,data={"a":1,"b":2},header=X-Mode: local,status-code=202`, `{"a":1,"b":2}`},
		{"spaces.plugin", `data-type=text data=hello world header="X-Mode:local|Content-Type:application/json" status-code=202`, "hello world"},
		{"mixed.plugin", `data-type=text data='{}', status-code=202 header="Content-Type:application/json|X-Mode:local"`, "{}"},
		{"base64.sgmodule", `data-type=base64 data="e30=" status-code=202 header="content-type: application/json|x-mode: local"`, "{}"},
	} {
		t.Run(tc.file, func(t *testing.T) {
			in := moduleInput{URL: "https://assets.test/" + tc.file, Source: `[MITM]
hostname = example.com
[Map Local]
^https://example\.com/demo ` + tc.options}
			got := debugResult(t, in, debugSample())
			if got.Error != "" || !got.LocalReply || len(got.Warnings) != 0 {
				t.Fatalf("local reply: %+v", got)
			}
			res := got.After.Response
			if res.Status != 202 || res.Body != tc.body || res.Headers.Get("Content-Type") != "application/json" || res.Headers.Get("X-Mode") != "local" {
				t.Fatalf("unexpected local response: %+v", res)
			}
		})
	}
}

func TestRealWorldSurgeOptionalScripts(t *testing.T) {
	const active = "https://assets.test/panel.js"
	in := moduleInput{Source: `#!arguments=task:"# Daily"
[Panel]
Status = title="Status", script-name=Read status
[Script]
#!PROFILE-VERSION-REQUIRED 10 Read status = type=generic, script-path=https://assets.test/panel.js
{{{task}}}=type=cron,cronexp="0 7 * * *",script-path=https://assets.test/daily.js`,
		Scripts: map[string]string{active: "$done({})"}}
	out, tls, _ := importedModuleForTest(t, in)
	if !slices.Equal(out.ScriptURLs, []string{active}) || len(tls.Jobs) != 1 || len(out.Panels) != 1 || out.Panels[0].Job != "Read status" || len(out.Warnings) != 0 {
		t.Fatalf("expected only the panel job: %+v", out)
	}
	in.Values = map[string]string{"task": "Daily"}
	out, _, _ = importedModuleForTest(t, in)
	if !slices.Equal(out.ScriptURLs, []string{active, "https://assets.test/daily.js"}) {
		t.Fatalf("missing enabled task: %+v", out)
	}
}

func TestRealWorldSurgeRoutesAndExclusions(t *testing.T) {
	in := moduleInput{Source: `[Rule]
DOMAIN,ads.example.com,REJECT-NO-DROP,pre-matching,extended-matching
AND,((DOMAIN,video.example.com,extended-matching),(DEST-PORT,443)),REJECT
DEST-PORT,443,REJECT-NO-DROP,extended-matching
AND,((DOMAIN,video.example.com,unknown),(DEST-PORT,443)),REJECT
AND,((DOMAIN,video.example.com),(NOT,((DOMAIN,ignore.example.com,extended-matching)))),REJECT
DOMAIN-WILDCARD,*edge*.example.com,REJECT
DOMAIN-WILDCARD,*edge*.co.uk,REJECT
DOMAIN-WILDCARD,**.example.com,REJECT
[MITM]
hostname = %INSERT% -private.example.com:443
hostname-disabled = %INSERT% skip.example.com`}
	out, scopes, err := compileModule(in)
	if err != nil || len(scopes)+len(out.Routes.pre)+len(out.Routes.rules) != 0 || len(out.Warnings) == 0 {
		t.Fatalf("unauthorized policy: %+v, %v", out, err)
	}
	in.AllowPolicy = true
	out, scopes, err = compileModule(in)
	if err != nil || !slices.Equal(out.Routes.pre, []string{"DOMAIN,ads.example.com,REJECT"}) ||
		!slices.Equal(out.Routes.rules, []string{"AND,((DOMAIN,video.example.com),(DST-PORT,443)),REJECT", "DOMAIN-WILDCARD,*edge*.example.com,REJECT"}) ||
		len(scopes) != 0 || len(out.Bypass) != 0 {
		t.Fatalf("unexpected policy: %+v, %v", out, err)
	}
}

func TestRealWorldLoonDefaultProxy(t *testing.T) {
	in := moduleInput{URL: "https://assets.test/example.lpx", AllowPolicy: true, Source: `[Rule]
DOMAIN-SUFFIX,video.example.com
IP-CIDR,192.0.2.0/24,no-resolve`}
	out, err := parseExternalModule(in)
	if err != nil || out.Format != "Loon" {
		t.Fatalf("Loon rules: %+v, %v", out, err)
	}
	raw := config.DefaultRawConfig()
	raw.Rule = []string{"MATCH,DIRECT"}
	out.Routes.apply(raw)
	if !slices.Equal(raw.Rule, []string{"MATCH,DIRECT"}) {
		t.Fatalf("implicit target without a matching proxy group: %v", raw.Rule)
	}
	raw.ProxyGroup = []map[string]any{{"name": "PROXY"}}
	out.Routes.apply(raw)
	if !slices.Equal(raw.Rule, []string{"DOMAIN-SUFFIX,video.example.com,PROXY", "IP-CIDR,192.0.2.0/24,PROXY,no-resolve", "MATCH,DIRECT"}) {
		t.Fatalf("implicit PROXY rules: %v", raw.Rule)
	}
}

func TestRealWorldLoonLegacyParameters(t *testing.T) {
	in := moduleInput{Source: `#!input = app,Sample
#!select = color,blue,red
#!switch = active,true
[MITM]
hostname = example.com
[Header Rewrite]
http-request ^https://example\.com/ header-add X-Display "{app} {color} {active}"`,
		Values: map[string]string{"color": "red"}}
	out, tls, _ := importedModuleForTest(t, in)
	if out.Format != "Loon" || len(out.Parameters) != 3 || !slices.Equal(out.Parameters[1].Choices, []string{"blue", "red"}) ||
		out.Parameters[2].Kind != "toggle" || len(tls.Rules) != 1 || tls.Rules[0].New != "Sample red true" {
		t.Fatalf("legacy parameters: %+v", out)
	}
}

func TestRealWorldLoonScriptArguments(t *testing.T) {
	const script = "https://assets.test/args.js"
	in := moduleInput{Source: `[Argument]
active = switch,true
label = input,"default"
count = input,7,type=number
flag = switch,false
[MITM]
hostname = example.com
[Script]
http-request ^https://example\.com/ script-path = https://assets.test/args.js,argument=[{label},{count},{flag}],enable = {active},tag=Inspect
[Rewrite]
^https://example\.com/other - reject`,
		Values:  map[string]string{"label": "one,two"},
		Scripts: map[string]string{script: `$done({body:JSON.stringify([$argument.label,$argument.count,$argument.flag])})`}}
	got := debugResult(t, in, debugSample())
	if got.Error != "" || len(got.Matches) != 1 || got.After.Request.Body != `["one,two",7,false]` {
		t.Fatalf("typed script argument: %+v", got)
	}
	in.Values["label"] = `a[",tag=oops`
	in.Values["active"] = "false"
	in.Scripts = nil
	out, tls, _ := importedModuleForTest(t, in)
	if len(out.ScriptURLs) != 0 || len(tls.Rules) != 1 || tls.Rules[0].Action != "reject" {
		t.Fatalf("disabled script still required: %+v", out)
	}
}

func TestRealWorldLoonConditionalMock(t *testing.T) {
	const mockBody = `{"a":"one, # two"}`
	const filter = `.items |= map(select(.kind == "ok"))`
	const source = `[MITM]
hostname = example.com
[Argument]
active = switch,true
[Rewrite]
response if (${active} == true) && (${url} ~= /demo$/ || ${url} ~= /other$/) && ${request.method} == "POST" then response.body.mock("json", ` + "`" + mockBody + "`" + `, 201) | response.header.set("X-Mock", "on")
response if ${url} == "https://example.com/base64" then response.body.mock("text", "dGVzdA==", 200, true) | response.header.set("X-Mock", "on")
response if ${url} ~= /items$/ then response.json.jq(` + "`" + filter + "`)"
	out, tls, _ := importedModuleForTest(t, moduleInput{Source: source})
	if len(out.Warnings) != 0 || len(tls.Rules) != 3 || tls.Rules[2].New != filter {
		t.Fatalf("backtick filter: %+v", out)
	}
	for _, tc := range []struct {
		path, method, active string
		status               int
		body                 string
	}{
		{"demo", "POST", "true", 201, mockBody},
		{"other", "POST", "true", 201, mockBody},
		{"base64", "POST", "false", 200, "test"},
		{"demo", "POST", "false", 0, ""},
		{"demo", "GET", "true", 0, ""},
		{"else", "POST", "true", 0, ""},
	} {
		sample := debugSample()
		sample["url"], sample["method"] = "https://example.com/"+tc.path, tc.method
		got := debugResult(t, moduleInput{Source: source, Values: map[string]string{"active": tc.active}}, sample)
		if got.Error != "" || got.LocalReply != (tc.status != 0) || len(got.Warnings) > 0 {
			t.Fatalf("%+v: %+v", tc, got)
		}
		res := got.After.Response
		if tc.status != 0 && (res.Status != tc.status || res.Body != tc.body || res.Headers.Get("X-Mock") != "on") {
			t.Errorf("%+v: %+v", tc, res)
		}
	}
}

func TestRealWorldLoonSkipsUnsupportedMock(t *testing.T) {
	in := moduleInput{Source: `[MITM]
hostname = example.com
[Argument]
active = switch,true
[Rewrite]
response if ${active} == true || ${url} ~= /other/ then response.body.mock("text", "all")
response if ${active} == true then response.body.mock("text", "all")
response if ${url} ~= /demo/ && ${response.status} == 200 then response.body.mock("text", "status")
response if ${url} ~= /demo/ then response.body.mock("text", "broken", 200, true)
response if ${url} ~= /demo/ then response.body.mock("text", "partial") | unknown()
request if ${url} ~= /other/ then reject`}
	out, tls, _ := importedModuleForTest(t, in)
	if len(out.Warnings) < 5 || len(tls.Rules) != 1 || tls.Rules[0].Action != "reject-drop" {
		t.Fatalf("unsupported guard or action produced a partial rewrite: %+v", out)
	}
}

func TestRealWorldSurgeRequirements(t *testing.T) {
	in := moduleInput{AllowPolicy: true, Source: `[Rule]
DOMAIN,ads.example.com,REJECT,extended-matching //!REQUIREMENT "'{{{ads}}}' != 'NO'"
DOMAIN,disabled.example.com,REJECT //!REQUIREMENT SYSTEM=='macOS'
DOMAIN,safe.example.com,DIRECT
[Script]
Optional = type=generic,script-path=https://assets.test/demo.js //!REQUIREMENT "'{{{ads}}}' == 'YES'"
[Map Local]
/demo data-type=text data="OK" //!REQUIREMENT "'{{{ads}}}' != 'NO'"
[MITM]
hostname = example.com
#!arguments=ads:YES`}
	out, scopes, err := compileModule(in)
	if err != nil || len(scopes) != 1 || len(out.Routes.rules) != 2 || len(out.ScriptURLs) != 1 || len(out.Warnings) == 0 {
		t.Fatalf("enabled: %+v, %v", out, err)
	}
	in.Values = map[string]string{"ads": "NO"}
	out, scopes, err = compileModule(in)
	if err != nil || len(scopes) != 0 || !slices.Equal(out.Routes.rules, []string{"DOMAIN,safe.example.com,DIRECT"}) || len(out.ScriptURLs) != 0 {
		t.Fatalf("disabled: %+v, %v", out, err)
	}
}

func TestRealWorldCachedPanelUpgrade(t *testing.T) {
	for _, source := range []string{
		`[MITM]
hostname = reader.test
[URL Rewrite]
/banners - reject
[Panel]
Report = title=Report, script-name=Refresh
[Script]
#!PROFILE-VERSION-REQUIRED 10 Refresh = type=generic, script-path=https://assets.test/report.js`,
		`http:
  mitm: [reader.test]
  url-rewrite: ['/banners - reject']
tiles: [{name: refresh, title: Report}]
script-providers:
  refresh: {url: https://assets.test/report.js}`,
	} {
		in := moduleInput{Enabled: true, Source: source}
		out, _, _ := importedModuleForTest(t, in)
		if !slices.Equal(out.ScriptURLs, []string{"https://assets.test/report.js"}) {
			t.Fatalf("refresh did not discover new dependency: %+v", out)
		}
		data, err := json.Marshal([]moduleInput{in})
		if err != nil {
			t.Fatal(err)
		}
		scopes, err := decodeModuleCatalog(bytes.NewReader(data), new(config.RawConfig))
		if err != nil || len(scopes) != 1 || len(scopes[0].Rules) != 1 || len(scopes[0].Jobs) != 0 {
			t.Fatalf("old catalog cannot start without the new panel: %+v %v", scopes, err)
		}
	}
}

func TestRealWorldPanelDoesNotMakeRegularScriptsOptional(t *testing.T) {
	in := moduleInput{Enabled: true, Source: `[Panel]
Report = title=Report, script-name=Refresh
[Script]
#!PROFILE-VERSION-REQUIRED 10 Refresh = type=generic, script-path=https://assets.test/report.js
Daily = type=cron, cronexp="0 9 * * *", script-path=https://assets.test/report.js`}
	data, err := json.Marshal([]moduleInput{in})
	if err != nil {
		t.Fatal(err)
	}
	if _, err := decodeModuleCatalog(bytes.NewReader(data), new(config.RawConfig)); err == nil {
		t.Fatal("regular script dependency silently skipped")
	}
}
