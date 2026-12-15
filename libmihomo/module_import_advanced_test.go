package libmihomo

import (
	"strings"
	"testing"

	"github.com/metacubex/mihomo/config"
	"github.com/metacubex/mihomo/rewrite"
)

func TestImportLoonConditions(t *testing.T) {
	in := moduleInput{Source: `[MITM]
hostname = demo.test
[Rewrite]
request if ${url} ~= /^https:\/\/demo\.test\/a/i && (${request.method} == "GET" || ${request.method} == "HEAD") then request.header.set("X-A","1") | request.header.del("X-B")
response if ${url} ~= /data/ && ${response.status} == 200 then response.json.delete("meta.debug") | response.json.replace("meta.count", 3)
request if ${request.foo} == "x" then reject
request if ${url} ~= /unsafe/ then request.header.add("Lost","yes") | unsupported()
[Script]
response if ${url} ~= /script/ && ${response.header['Content-Type']} ~= /json/i then script("https://demo.test/action.js") with tag="task"`,
		Scripts: map[string]string{"https://demo.test/action.js": "$done({})"}}
	out, scopes, err := compileModule(in)
	if err != nil || len(scopes) != 1 || len(scopes[0].Rules) != 4 || len(out.Warnings) != 2 {
		t.Fatalf("compile: %v %+v", err, out)
	}
	if err := new(config.Config).ApplyMitmModules(scopes); err != nil {
		t.Fatal(err)
	}
	r := scopes[0].Rules
	if len(r[0].WhenAny) != 2 || len(r[1].WhenAny) != 2 || len(r[2].WhenAny) != 1 || len(r[3].WhenAny) != 1 || r[3].Description != "task" {
		t.Fatalf("missing conditions: %+v", r)
	}
}

func TestImportQXHeadAndJSON(t *testing.T) {
	out, scopes, err := compileModule(moduleInput{Source: `hostname = demo.test
^https://demo.test/ User-Agent: Example.+ url-and-header reject
^https://demo.test/data url response-body-json-replace item.flag false item.id 4
^https://demo.test/other url response-json-add item.label "hello world"`})
	if err != nil || len(scopes) != 1 || len(scopes[0].Rules) != 3 || len(out.Warnings) != 0 {
		t.Fatalf("compile: %v %+v", err, out)
	}
	if err := new(config.Config).ApplyMitmModules(scopes); err != nil {
		t.Fatal(err)
	}
	if len(scopes[0].Rules[0].WhenAny) != 1 || scopes[0].Rules[0].WhenAny[0][0].Pattern != "User-Agent: Example.+" {
		t.Fatal("lost QX head filter")
	}
	expression := scopes[0].Rules[1].New
	for _, part := range []string{`has("item")`, `.["flag"] = false`, `.["id"] = 4`} {
		if !strings.Contains(expression, part) {
			t.Fatalf("missing %q in %s", part, expression)
		}
	}
}

func TestImportBodyReplacementPairs(t *testing.T) {
	_, scopes, err := compileModule(moduleInput{Source: `[MITM]
hostname = example.test
[Body Rewrite]
http-response ^https://example.test/ "first" "second" "(second)" "$1 and third"`})
	if err != nil {
		t.Fatal(err)
	}
	rule, err := rewrite.ParseRewrite(scopes[0].Rules[0])
	if err != nil {
		t.Fatal(err)
	}
	if got := rule.ReplaceSubPayload("first"); got != "second and third" {
		t.Fatalf("got %q", got)
	}
}

func TestImportTypedScriptAndURLTemplate(t *testing.T) {
	in := moduleInput{ID: "demo", Source: `[MITM]
hostname = demo.test
[Argument]
count = input, 7, type=number
flag = switch, true
label = input, "test"
[Rewrite]
request if ${url} ~= /^https:\/\/demo\.test\/(\d+)/ as path then redirect(302,"https://example.test/new/${path.1}")
request if ${url} ~= /demo/ as path then redirect(302,"https://example.test/new/${path.2}")
[Script]
generic then script("https://demo.test/a.js", {${count}, ${flag}, ${label}}) with tag="Check"`,
		Scripts: map[string]string{"https://demo.test/a.js": `$done([typeof $argument.count, $argument.count, typeof $argument.flag, $argument.flag, $argument.label]);`}}
	out, scopes, err := compileModule(in)
	if err != nil || len(scopes) != 1 || len(scopes[0].Rules) != 1 || len(scopes[0].Jobs) != 1 || len(out.Warnings) != 1 {
		t.Fatalf("typed import: %v %+v", err, out)
	}
	r, err := rewrite.ParseRewrite(scopes[0].Rules[0])
	if err != nil {
		t.Fatal(err)
	}
	if got := r.ReplaceURLPayload([]string{"whole", "123"}); got != "https://example.test/new/123" {
		t.Fatalf("redirect %q", got)
	}
	if got := r.ReplaceURLPayload([]string{"whole", "a\r\nb"}); got != "" {
		t.Fatalf("unsafe redirect %q", got)
	}
	result, err := rewrite.RunModuleScriptTask(t.Context(), scopes[0].Jobs[0].Script, "generic", "", nil, in.ID)
	if err != nil || result != `["number",7,"boolean",true,"test"]` {
		t.Fatalf("typed result: %s %v", result, err)
	}
}
