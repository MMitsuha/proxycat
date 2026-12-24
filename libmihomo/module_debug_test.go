package libmihomo

import (
	"encoding/json"
	"strings"
	"testing"
	"time"
)

// Exercise the same one-shot JSON boundary as the host app. No tunnel or
// process-wide script callbacks are configured for these tests.
func debugSample() map[string]any {
	return map[string]any{
		"url": "https://example.com/demo", "method": "POST", "status": 200,
		"requestHeaders": "Content-Type: application/json\nX-Test: one\nX-Test: two",
		"requestBody":    `{"value":"old"}`, "responseHeaders": "Content-Type: application/json",
		"responseBody": `{"ok":false}`,
	}
}

func debugResult(t *testing.T, module moduleInput, sample map[string]any) moduleDebugResult {
	t.Helper()
	data, err := json.Marshal(map[string]any{"module": module, "sample": sample})
	if err != nil {
		t.Fatal(err)
	}
	var got moduleDebugResult
	if err := json.Unmarshal([]byte(DebugModule(string(data))), &got); err != nil {
		t.Fatal(err)
	}
	return got
}

func TestModuleDebugOrderedPhases(t *testing.T) {
	module := moduleInput{Source: `
parameters:
  - {key: text, default: demo}
mitm:
  domain: [example.com]
  rules:
    - {url: demo, action: reject, enabled: false}
    - {url: demo, action: reject, method: GET}
    - {url: 'https://example[.]com/(.*)', action: request-header, header: X-Path, operation: set, new: '${1}', url-template: true, continue: true}
    - url: demo
      action: request-body
      request-headers: {X-Test: '^two$', X-Path: '^demo$'}
      old: 'old'
      new: '{{text}}'
    - {url: demo, action: reject}
    - url: demo
      action: response-body
      response-status: 200
      when-any:
        - [{field: request.method, pattern: '^POST$'}, {field: response.header, header: X-Missing, missing: true}]
      old: 'false'
      new: 'true'`, Values: map[string]string{"text": "sample"}}
	sample := debugSample()
	sample["pattern"] = `^https://example[.]com/demo$`
	got := debugResult(t, module, sample)
	if got.Error != "" || !got.InScope || got.PatternMatched == nil || !*got.PatternMatched || got.ElapsedMS <= 0 {
		t.Fatalf("wrong match or timing: %+v", got)
	}
	if got.Before.Request.Body != `{"value":"old"}` || got.Before.Request.Headers.Get("X-Path") != "" ||
		got.After.Request.Headers.Get("X-Path") != "demo" || got.After.Request.Body != `{"value":"sample"}` ||
		got.Before.Response.Body != `{"ok":false}` || got.After.Response.Body != `{"ok":true}` {
		t.Fatalf("wrong exchange: %+v", got)
	}
	if len(got.Matches) != 3 || got.Matches[0].Index != 3 || got.Matches[2].Phase != "response" ||
		got.Matches[2].Action != "response-body" || got.Matches[2].Pattern != "demo" || !got.Matches[2].Changed {
		t.Fatalf("wrong matches: %+v", got.Matches)
	}
}

func TestModuleDebugScopeAndLocalReply(t *testing.T) {
	module := moduleInput{Source: `[MITM]
hostname = primary.test, *.extra.test:8443, -skip.extra.test:8443
[URL Rewrite]
^https:// - reject-dict`}
	for _, tc := range []struct {
		host  string
		match bool
	}{{"primary.test", true}, {"primary.test:8443", false}, {"foo.extra.test:8443", true},
		{"skip.extra.test:8443", false}, {"foo.extra.test", false}} {
		sample := debugSample()
		sample["url"] = "https://" + tc.host + "/demo"
		got := debugResult(t, module, sample)
		if got.Error != "" || got.InScope != tc.match || got.LocalReply != tc.match || (got.After.Response.Body == "{}") != tc.match {
			t.Errorf("unexpected scope for %s: %+v", tc.host, got)
		}
	}
}

func TestModuleDebugNativeScriptAndReply(t *testing.T) {
	module := moduleInput{Source: `mitm:
  domain: [example.com]
  rules:
    - url: demo
      action: request-js
      script: |
        function rewrite(message) {
          console.log("method", message.method)
          return proxycat.respond({status: 201, body: message.body, headers: {"X-Example":"test"}})
        }
    - {url: demo, action: response-body, new: unreachable}`}
	got := debugResult(t, module, debugSample())
	if got.Error != "" || !got.LocalReply || got.After.Response.Status != 201 || got.After.Response.Body != `{"value":"old"}` ||
		got.After.Response.Headers.Get("X-Example") != "test" || len(got.Matches) != 1 || len(got.Logs) != 1 || !strings.Contains(got.Logs[0], "method POST") {
		t.Fatalf("unexpected reply: %+v", got)
	}
}

func TestModuleDebugCachedScriptAndRestrictions(t *testing.T) {
	const address = "https://assets.test/example.js"
	module := moduleInput{Source: `[MITM]
hostname = example.com
[Script]
Test = type=http-response,pattern=demo,script-path=https://assets.test/example.js,argument=demo`,
		ID: "saved", NetworkHosts: []string{"example.com"}, AllowControl: true, AllowPolicy: true}
	got := debugResult(t, module, debugSample())
	if got.Error == "" {
		t.Fatal("missing script was silently skipped")
	}
	module.Scripts = map[string]string{address: `console.log($argument); $done({body:$request.method + $argument, status:202})`}
	got = debugResult(t, module, debugSample())
	if got.Error != "" || got.After.Response.Body != "POSTdemo" || got.After.Response.Status != 202 || len(got.Logs) != 1 {
		t.Fatalf("wrong imported result: %+v", got)
	}
	for _, op := range []string{`fetch("https://example.com")`, `$httpClient.get("https://example.com",()=>{})`,
		`$persistentStore.write("test", "sample")`, `storage.getItem("sample")`, `$notification.post("example")`,
		`proxycat.selected("example")`, `notify("example")`} {
		module.Scripts[address] = op + `; $done({body:"changed"})`
		got = debugResult(t, module, debugSample())
		if got.Error == "" || got.After.Response.Body != `{"ok":false}` {
			t.Errorf("side effect allowed for %s: %+v", op, got)
		}
	}
	module.Scripts[address] = "while(true){}"
	start := time.Now()
	got = debugResult(t, module, debugSample())
	if got.Error == "" || time.Since(start) > 3*time.Second {
		t.Fatalf("unbounded script: %+v", got)
	}
}

func TestModuleDebugRejectsInvalidOrSensitiveSamples(t *testing.T) {
	module := moduleInput{Source: `mitm:
  domain: [example.com]
  rules: [{url: demo, action: reject}]`}
	for key, value := range map[string]any{
		"url": "https://user:do-not-echo@example.com/demo", "requestHeaders": "Authorization: do-not-echo",
		"responseHeaders": "Set-Cookie: do-not-echo", "status": 900, "method": "GET\n", "pattern": "[",
		"responseBody": strings.Repeat("a", 129<<10),
	} {
		sample := debugSample()
		sample[key] = value
		got := debugResult(t, module, sample)
		data, _ := json.Marshal(got)
		if got.Error == "" || strings.Contains(string(data), "do-not-echo") || len(got.Matches) != 0 {
			t.Errorf("invalid %s accepted or echoed", key)
		}
	}
	module.Source = strings.ReplaceAll(module.Source, "example.com", "geosite:test")
	if got := debugResult(t, module, debugSample()); got.Error == "" || !strings.Contains(got.Error, "offline") {
		t.Fatalf("external domain lists must not be loaded: %+v", got)
	}
}

func TestModuleDebugDoesNotExposeCredentialsInMessages(t *testing.T) {
	module := moduleInput{Source: `mitm:
  domain: [example.com]
  rules: [{url: demo, action: reject}]`}
	for key, value := range map[string]string{
		"url":            "https://example.com/demo?access_token=do-not-echo",
		"requestBody":    `{"nested":{"password":"do-not-echo"}}`,
		"responseBody":   "field=test&api_key=do-not-echo",
		"requestHeaders": "X-Example: Bearer do-not-echo",
	} {
		sample := debugSample()
		sample[key] = value
		got := debugResult(t, module, sample)
		if got.Error == "" || got.Before != nil || got.After != nil || len(got.Matches) > 0 {
			t.Errorf("sensitive %s accepted", key)
		}
	}
}

func TestModuleDebugLogsAndScriptStateArePrivateToOneRun(t *testing.T) {
	module := moduleInput{Source: `mitm:
  domain: [example.com]
  rules:
    - url: demo
      action: response-js
      script: |
        function rewrite(m) {
          const invocation = globalThis.invocations = (globalThis.invocations ?? 0) + 1
          for (let i=0; i<80; i++) console.log("x".repeat(2000))
          m.body = String(invocation)
          return m
        }`}
	for range 2 {
		got := debugResult(t, module, debugSample())
		if got.Error != "" || got.After.Response.Body != "1" || len(got.Logs) != 32 || len(got.Logs[0]) > 512 {
			t.Fatalf("unexpected state or logs: %q (%d entries)", got.Error, len(got.Logs))
		}
	}
}

func TestModuleDebugUnsupportedActionAndNoMatch(t *testing.T) {
	module := moduleInput{Source: `mitm:
  domain: [example.com]
  rules:
    - {url: demo, action: response-json, response-status: 202, new: '.ok = true'}`}
	sample := debugSample()
	sample["pattern"] = "missing"
	got := debugResult(t, module, sample)
	if got.Error != "" || got.PatternMatched == nil || *got.PatternMatched || got.Checked != 1 || got.ConditionsMissed != 1 || len(got.Matches) != 0 {
		t.Fatalf("wrong condition diagnostics: %+v", got)
	}
	sample["status"] = 202
	got = debugResult(t, module, sample)
	if !strings.Contains(got.Error, "jq") || len(got.Matches) != 1 || got.Matches[0].Changed || got.Before.Response.Body != got.After.Response.Body {
		t.Fatalf("unsupported action appeared to succeed: %+v", got)
	}
}
