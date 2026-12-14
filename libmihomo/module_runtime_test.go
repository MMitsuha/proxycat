package libmihomo

import (
	"context"
	"encoding/json"
	"os"
	"strings"
	"testing"
	"time"

	"github.com/metacubex/mihomo/component/scriptjob"
	"github.com/metacubex/mihomo/config"
	"github.com/metacubex/mihomo/rewrite"
)

func TestPanelExampleAndPolicyRevocation(t *testing.T) {
	source, err := os.ReadFile("../docs/examples/module-panel.yaml")
	if err != nil {
		t.Fatal(err)
	}
	in := moduleInput{ID: "8ca3824b-c8f0-4f1a-803a-179b2e2a1066", Source: string(source), AllowPolicy: true}
	out, scopes, err := compileModule(in)
	if err != nil {
		t.Fatal(err)
	}
	cfg := new(config.Config)
	if err := cfg.ApplyMitmModules(scopes); err != nil {
		t.Fatal(err)
	}
	if len(out.Panels) != 1 || len(cfg.ScriptJobs) != 3 || !cfg.ModulePolicies[in.ID] || cfg.ScriptJobs[0].Kind != "panel" {
		t.Fatalf("invalid panel jobs or grant: %+v", out)
	}
	rewrite.SetScriptPolicy(func(id, group, target string) string {
		if !cfg.ModulePolicies[id] || group != "test" {
			return "null"
		}
		if target == "next" {
			return "true"
		}
		return `{"now":"demo","all":["demo","next"]}`
	})
	defer rewrite.SetScriptPolicy(nil)
	run := func(id string) string {
		code := rewrite.CompatScript(`$done({now:proxycat.selected("test"),ok:$surge.setSelectGroupPolicy("test","next")})`, "", "surge", true)
		result, err := rewrite.RunModuleScriptTask(t.Context(), code, "panel", "button", nil, id)
		if err != nil {
			t.Fatal(err)
		}
		return result
	}
	if got := run(in.ID); got != `{"now":"demo","ok":true}` {
		t.Fatalf("wrong policy result: %s", got)
	}
	if got := run("other"); got != `{"now":null,"ok":false}` {
		t.Fatalf("unexpected access: %s", got)
	}
	rewrite.SetScriptPolicy(nil)
	if got := run(in.ID); got != `{"now":null,"ok":false}` {
		t.Fatalf("grant survived reload: %s", got)
	}
}

func TestModuleRuntimePanelNodeAndEvent(t *testing.T) {
	in := moduleInput{ID: "test-module", Source: `#!name=Transport
[Panel]
Details = script-name=Draw, title=Status, update-interval=5
[Script]
Draw = type=generic,script-path=https://assets.test/draw.js
Node = type=generic,script-path=https://assets.test/node.js
Change = type=event,event-name=network-changed,script-path=https://assets.test/event.js`, Scripts: map[string]string{
		"https://assets.test/draw.js":  `$done({title:"Status",content:$trigger})`,
		"https://assets.test/node.js":  `$done($environment.params.node)`,
		"https://assets.test/event.js": `$notification.post("Event","",$event.event);$done({})`,
	}}
	out, scopes, err := compileModule(in)
	if err != nil || len(out.Panels) != 1 || out.Panels[0].Job != "Draw" || out.Panels[0].Interval != 60 {
		t.Fatalf("panel: %+v %v", out, err)
	}
	cfg := new(config.Config)
	if err := cfg.ApplyMitmModules(scopes); err != nil {
		t.Fatal(err)
	}
	var registry scriptjob.Registry
	events := make(chan string, 2)
	rewrite.SetScriptNotifier(func(_, body string) bool { events <- body; return true })
	defer rewrite.SetScriptNotifier(nil)
	registry.Replace(cfg.ScriptJobs)
	defer registry.Replace(nil)
	jobs := registry.List()
	if len(jobs) != 3 || jobs[0].Kind != "panel" || jobs[0].ModuleID != in.ID || jobs[0].RawName != "Draw" || jobs[1].Kind != "generic" {
		t.Fatalf("job info: %+v", jobs)
	}
	run := func(job scriptjob.Info, input string) string {
		s, err := registry.Run(context.Background(), job.Name, job.ID, input)
		if err != nil {
			t.Fatal(err)
		}
		return s
	}
	var panel map[string]string
	if json.Unmarshal([]byte(run(jobs[0], "auto-interval")), &panel) != nil || panel["content"] != "auto-interval" {
		t.Fatalf("result: %+v", panel)
	}
	if s := run(jobs[1], "Demo node"); s != "Demo node" {
		t.Fatalf("node result %q", s)
	}
	registry.Dispatch("network-changed")
	select {
	case body := <-events:
		if body != "network-changed" {
			t.Fatalf("event %q", body)
		}
	case <-time.After(2 * time.Second):
		t.Fatal("network change not delivered")
	}
	registry.Replace(nil)
	if _, err := registry.Run(context.Background(), jobs[0].Name, jobs[0].ID, "button"); err == nil {
		t.Fatal("ran stale panel")
	}
}

func TestModuleSeparateHostPorts(t *testing.T) {
	in := moduleInput{ID: "abc", Source: `[MITM]
hostname = primary.test, -skip.extra.test:8443, *.extra.test:8443
[URL Rewrite]
^https:// - reject`}
	out, scopes, err := compileModule(in)
	if err != nil {
		t.Fatal(err)
	}
	cfg := new(config.Config)
	if err := cfg.ApplyMitmModules(scopes); err != nil {
		t.Fatal(err)
	}
	if len(cfg.Mitm.Layers) != 2 || len(out.Warnings) > 0 {
		t.Fatalf("missing scopes: %+v", out)
	}
	check := func(host string, port uint16, want bool) {
		t.Helper()
		got := false
		for _, layer := range cfg.Mitm.Layers {
			if layer.ShouldHandle(port) && layer.ShouldHandleDomain(host) {
				got = true
			}
		}
		if want != got {
			t.Fatalf("unexpected match %s:%d = %v", host, port, got)
		}
	}
	check("primary.test", 443, true)
	check("primary.test", 8443, false)
	check("ok.extra.test", 8443, true)
	check("skip.extra.test", 8443, false)
	check("ok.extra.test", 443, false)
	first := moduleScopeKey(scopes, in, out)
	in.Source = strings.ReplaceAll(in.Source, "8443", "9443")
	next, scopes, err := compileModule(in)
	if err != nil || first == moduleScopeKey(scopes, in, next) {
		t.Fatal("port change not reflected in authorization key")
	}
}
