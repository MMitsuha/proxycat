package libmihomo

import (
	"testing"

	C "github.com/metacubex/mihomo/constant"
	"github.com/metacubex/mihomo/rewrite"
)

// Minimal, offline examples of syntax used in public module catalogs.
func TestImportedURLRuleWithCommaAndExplicitScope(t *testing.T) {
	in := moduleInput{Source: `[Rule]
URL-REGEX,^https://news[.]example[.]org/item/\d{2,4}\_preview$,REJECT
[MITM]
hostname=news.example.org`}
	_, scopes, err := compileModule(in)
	if err != nil || len(scopes) != 1 || len(scopes[0].Rules) != 1 {
		t.Fatalf("scopes: %+v, %v", scopes, err)
	}
	r := scopes[0].Rules[0]
	compiled, err := rewrite.ParseRewrite(r)
	if err != nil || r.Action != C.MitmReject {
		t.Fatalf("rule: %+v, %v", r, err)
	}
	if match, err := compiled.URLRegx().MatchString("https://news.example.org/item/12_preview"); err != nil || !match {
		t.Fatal("URL-REGEX lost quantifier or escaped underscore")
	}
	if normalizeImportedPattern(`\\_`) != `\\_` {
		t.Fatal("modified escaped backslash")
	}
	if _, _, err := compileModule(moduleInput{Source: "[Rule]\nURL-REGEX,^https://,REJECT"}); err == nil {
		t.Fatal("missing scope accepted")
	}
}

func TestStashTypedSwitchAndScriptArgument(t *testing.T) {
	in := moduleInput{Source: `arguments-version: 1
arguments:
  hide: {type: switch, default: false, title: Hide}
cron:
  script:
    - {name: demo, cron: "0 7 * * *"}
script-providers:
  demo:
    payload: '$done(typeof $argument.hide + ":" + $argument.hide)'`}
	for _, value := range []string{"false", "true"} {
		if value == "true" {
			in.Values = map[string]string{"hide": value}
		}
		out, scopes, err := compileModule(in)
		if err != nil || len(out.Parameters) != 1 || out.Parameters[0].Kind != "toggle" || len(scopes) != 1 || len(scopes[0].Jobs) != 1 {
			t.Fatalf("%+v %v", out, err)
		}
		result, err := rewrite.RunScriptTask(t.Context(), scopes[0].Jobs[0].Script, "manual", "", nil)
		if err != nil || result != "boolean:"+value {
			t.Fatalf("typed switch: %q, %v", result, err)
		}
	}
}

func TestImportedBinaryBodyModeAlias(t *testing.T) {
	in := moduleInput{Source: `[Script]
demo=type=http-response,pattern=^https://news.example.org,script-path=https://assets.test/news.js,binary-body-mode=1
[MITM]
hostname=news.example.org`, Scripts: map[string]string{"https://assets.test/news.js": "$done({})"}}
	_, scopes, err := compileModule(in)
	if err != nil || len(scopes) != 1 || scopes[0].Rules[0].Action != C.MitmResponseJSBinary {
		t.Fatalf("wrong binary action: %+v, %v", scopes, err)
	}
}
