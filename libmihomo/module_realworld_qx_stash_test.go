package libmihomo

import (
	"slices"
	"testing"

	"github.com/metacubex/mihomo/component/scriptjob"
	"github.com/metacubex/mihomo/config"
)

// Reduced examples from public QX snippets. A match alone does not imply
// a valid redirect or a changed header, so check the resulting exchange.
func TestRealWorldQXSubstringRedirect(t *testing.T) {
	in := moduleInput{Source: `hostname = reader.test
(?<=view=)small(?=&) url 307 large
(?<=&page=)1[0-9](?=&) url 307 25
^https?://(www\.)?reader\.test/archive/ url 302 https://reader.test/books/
^https://reader\.test/old/(.+)$ url 302 https://reader.test/new/$1`}
	for _, tc := range []struct {
		url, location string
		status        int
		inScope       bool
	}{
		{"https://reader.test/list?view=small&page=2", "https://reader.test/list?view=large&page=2", 307, true},
		{"https://reader.test/list?view=large&page=12&sort=asc", "https://reader.test/list?view=large&page=25&sort=asc", 307, true},
		{"https://reader.test/archive/novels/10?sort=asc", "https://reader.test/books/novels/10?sort=asc", 302, true},
		{"https://reader.test/old/book", "https://reader.test/new/book", 302, true},
		{"https://reader.test/list?view=smaller&page=2", "", 200, true},
		{"https://other.test/list?view=small&page=2", "", 200, false},
	} {
		sample := debugSample()
		sample["url"] = tc.url
		got := debugResult(t, in, sample)
		if got.Error != "" || got.InScope != tc.inScope || got.LocalReply != (tc.location != "") || got.After == nil ||
			got.After.Response.Status != tc.status || got.After.Response.Headers.Get("Location") != tc.location {
			t.Errorf("%s: reply %+v, error %q, warnings %v", tc.url, got.After, got.Error, got.Warnings)
		}
	}
}

func TestRealWorldQXHeaderBoundaries(t *testing.T) {
	in := moduleInput{Source: `hostname = example.com
^https://example\.com/ url request-header (\r\n)User-Agent:.+(\r\n) request-header $1User-Agent: Test Reader$2
^https://example\.com/ url response-header \r\nCache-Control: (.+) response-header Cache-Control: private, $1`}
	// Header serialization sorts keys. Exercise both the first and a later line.
	for _, prefix := range []string{"", "Accept: text/plain\n"} {
		sample := debugSample()
		sample["requestHeaders"] = prefix + "User-Agent: Original\nX-Keep: yes"
		sample["responseHeaders"] = prefix + "Cache-Control: no-cache"
		got := debugResult(t, in, sample)
		if got.Error != "" || got.After == nil || got.After.Request.Headers.Get("User-Agent") != "Test Reader" ||
			got.After.Request.Headers.Get("X-Keep") != "yes" || got.After.Request.Headers.Get("Accept") != got.Before.Request.Headers.Get("Accept") ||
			got.After.Response.Headers.Get("Cache-Control") != "private, no-cache" ||
			got.After.Response.Headers.Get("Accept") != got.Before.Response.Headers.Get("Accept") {
			t.Errorf("prefix %q: exchange %+v, error %q", prefix, got.After, got.Error)
		}
	}
	sample := debugSample()
	sample["requestHeaders"] = "X-Note: User-Agent: Original"
	got := debugResult(t, in, sample)
	if got.Error != "" || got.After == nil || got.After.Request.Headers.Get("X-Note") != "User-Agent: Original" {
		t.Fatalf("matched a header name inside a value: %+v", got)
	}
}

func TestRealWorldQXRequestLineQuery(t *testing.T) {
	in := moduleInput{Source: `https:\/\/reader.test\/list\?.+&lang=(?!fr)(.*)$ url request-header \sHTTP/1\.1(\r\n) request-header &sort=asc HTTP/1.1$1
hostname = reader.test,reader-test.example`}
	for _, tc := range []struct{ url, suffix string }{
		{"https://reader.test/list?item=1%202&lang=en", "&sort=asc"},
		{"https://reader.test/list?item=1&lang=fr", ""},
		{"https://reader-test.example/list?src=https://reader.test/list?item=1&lang=en", ""},
	} {
		sample := debugSample()
		sample["url"] = tc.url
		got := debugResult(t, in, sample)
		if got.Error != "" || got.After == nil || got.LocalReply || got.After.Request.URL != tc.url+tc.suffix || got.After.Request.Headers.Get("X-Test") != "one" {
			t.Errorf("request line %q: %+v", tc.url, got)
		}
	}
}

func TestRealWorldStashTransparentPrefix(t *testing.T) {
	in := moduleInput{Source: `http:
  mitm: [reader.test]
  url-rewrite:
    - '^https?:\/\/reader\.test\/api\/ https://reader.test/v2/ transparent'`}
	sample := debugSample()
	sample["url"] = "https://reader.test/api/books/48?tab=info"
	got := debugResult(t, in, sample)
	if got.Error != "" || got.After == nil || got.LocalReply || got.After.Request.URL != "https://reader.test/v2/books/48?tab=info" {
		t.Fatalf("transparent prefix: %+v", got)
	}
}

func TestRealWorldQXRequestLineRewriteWarns(t *testing.T) {
	out, tls, _ := importedModuleForTest(t, moduleInput{Source: `hostname = reader.test
^https://.+/list\? url request-header \sHTTP/1\.1(\r\n) request-header &sort=asc HTTP/1.1$1
^https://reader\.test/empty url reject-dict`})
	if len(out.Warnings) == 0 || len(tls.Rules) != 1 || tls.Rules[0].Action != "reject-dict" {
		t.Fatalf("unsupported request-line rewrite was not skipped with a warning: %+v", out)
	}
}

func TestRealWorldStashTiles(t *testing.T) {
	const script = "https://assets.test/status.js"
	in := moduleInput{ID: "tiles", Source: `name: Report
manual: https://docs.test/report
tiles:
  - name: first
    title: First
    content: 'Checking\nnow'
    backgroundColor: '#123456'
    argument: '{"label":"first"}'
  - name: second
    argument: '{"label":"second"}'
  - {name: info, title: About}
script-providers:
  first: {url: https://assets.test/status.js}
  second: {url: https://assets.test/status.js}`}
	preview, _, _ := importedModuleForTest(t, in)
	if preview.Format != "Stash" || len(preview.Warnings) != 0 || !slices.Equal(preview.ScriptURLs, []string{script}) {
		t.Fatalf("unexpected resource discovery: %+v", preview)
	}
	in.Scripts = map[string]string{script: `$done(JSON.parse($argument).label)`}
	out, scopes, err := compileModule(in)
	if err != nil || len(out.Warnings) != 0 || len(out.Panels) != 3 || out.Panels[2].Job != "" ||
		out.Panels[0].Content != "Checking\nnow" || out.Panels[0].IconColor != "#123456" {
		t.Fatalf("tiles: %+v, warnings %v, error %v", out.Panels, out.Warnings, err)
	}
	cfg := new(config.Config)
	if err := cfg.ApplyMitmModules(scopes); err != nil {
		t.Fatal(err)
	}
	var registry scriptjob.Registry
	registry.Replace(cfg.ScriptJobs)
	defer registry.Replace(nil)
	jobs := registry.List()
	if len(jobs) != 2 {
		t.Fatalf("unexpected jobs: %+v", jobs)
	}
	for i, job := range jobs {
		got, err := registry.Run(t.Context(), job.Name, job.ID, "button")
		if err != nil || job.Kind != "panel" || job.RawName != out.Panels[i].Job || got != job.RawName {
			t.Fatalf("job %+v returned %q, error %v", job, got, err)
		}
	}
}

func TestRealWorldStashStaticTiles(t *testing.T) {
	in := moduleInput{Source: "tiles: [{name: notice, title: Info}]"}
	out, scopes, err := compileModule(in)
	if err != nil || out.Format != "Stash" || len(out.Panels) != 1 || len(scopes) != 0 {
		t.Fatalf("static tile: %+v, error %v", out, err)
	}
	in.Source = "tiles:\n  - {name: notice, title: Info}\n  - {name: notice, title: Duplicate}"
	if _, _, err := compileModule(in); err == nil {
		t.Fatal("accepted duplicate tile names")
	}
}
