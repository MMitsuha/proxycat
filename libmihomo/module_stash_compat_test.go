package libmihomo

import (
	"encoding/json"
	"slices"
	"testing"

	C "github.com/metacubex/mihomo/constant"
	"github.com/metacubex/mihomo/rewrite"
)

func TestStashSelectAndJSONFilter(t *testing.T) {
	const source = `arguments-version: 1
arguments:
  mode:
    type: select
    default: page
    options:
      - {value: redirect, label: Redirect}
      - {value: page, label: Page}
  clean: {type: switch, default: true}
  note: {type: input, default: sample}
cron:
  script:
    - name: preview
      cron: "0 1 * * *"
      argument: '{"mode":${args.mode|json},"clean":${args.clean|json},"note":${args.note|json}}'
script-providers:
  preview:
    payload: '$done(JSON.parse($argument))'`
	in := moduleInput{Source: source, Values: map[string]string{"note": `abc"\&<>`, "clean": "false"}}
	out, scopes, err := compileModule(in)
	if err != nil || len(scopes) != 1 || len(scopes[0].Jobs) != 1 || len(out.Parameters) != 3 {
		t.Fatalf("invalid import: %v, %v", err, out.Warnings)
	}
	mode := out.Parameters[0]
	if mode.Kind != "choice" || !slices.Equal(mode.Choices, []string{"redirect", "page"}) || mode.Default != "page" {
		t.Fatalf("wrong options: %+v", mode)
	}
	got, err := rewrite.RunScriptTask(t.Context(), scopes[0].Jobs[0].Script, "manual", "", nil)
	var fields map[string]any
	if err != nil || json.Unmarshal([]byte(got), &fields) != nil || fields["clean"] != false || fields["mode"] != "page" || fields["note"] != in.Values["note"] {
		t.Fatalf("incorrect JSON argument %q: %v", got, err)
	}
	in.Values["mode"] = "other"
	if _, _, err := compileModule(in); err == nil {
		t.Fatal("accepted a choice outside the supplied options")
	}
}

func TestStashHeaderAndParameterizedBody(t *testing.T) {
	const source = `arguments-version: 1
arguments:
  clean: {type: switch, default: true}
http:
  mitm: [api.example.org]
  header-rewrite:
    - '^https://api[.]example[.]org/ response-del alt-svc'
    - '^https://api[.]example[.]org/ request-add X-Check yes'
  body-rewrite:
    - '^https://api[.]example[.]org/list response-jq if ${args.clean} then del(.ad) else . end'`
	out, scopes, err := compileModule(moduleInput{Source: source, Values: map[string]string{"clean": "false"}})
	if err != nil || len(scopes) != 1 || len(scopes[0].Rules) != 3 || len(out.Warnings) != 0 {
		t.Fatalf("rules: %v %v", err, out.Warnings)
	}
	r := scopes[0].Rules
	if r[0].Action != C.MitmResponseHeader || r[0].Operation != "delete" || !r[0].Continue || r[1].Action != C.MitmRequestHeader || r[1].Operation != "add" || r[2].New != "if false then del(.ad) else . end" {
		t.Fatalf("unexpected translated rules: %+v", r)
	}
	if _, err := rewrite.ParseRewriteRules(r); err != nil {
		t.Fatal(err)
	}
}
