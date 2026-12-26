package libmihomo

import (
	"crypto/tls"
	"crypto/x509"
	"encoding/json"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"
	"time"
)

// Publish a complete catalog in one rename, as ModuleStore does in the host.
func writeE2EModuleCatalog(t *testing.T, path string, modules ...moduleInput) {
	t.Helper()
	data, err := json.Marshal(modules)
	if err != nil {
		t.Fatal(err)
	}
	if err := writeBytesAtomic(path, data, 0o600); err != nil {
		t.Fatal(err)
	}
}

// Exercise the same on-disk catalog through the live proxy across successful
// and rejected reloads. All upstream traffic terminates on the loopback server.
func TestE2EExternalModuleProxyReload(t *testing.T) {
	profile := tunnelTestSession(t)
	if profile == "" {
		return
	}
	catalog := filepath.Join(filepath.Dir(profile), "modules.json")
	SetModuleFilePath(catalog)
	var hits atomic.Int32
	server, upstreamCA := newLocalTestTLSServer(t, "books.e2e.test", http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		hits.Add(1)
		w.Header().Set("Cache-Control", "no-store")
		w.Header().Set("X-Seen-Agent", r.Header.Get("User-Agent"))
		if r.URL.Path == "/stats" {
			w.Header().Set("Content-Type", "application/json")
			_, _ = io.WriteString(w, `{"books":7,"hidden":true}`)
			return
		}
		_, _ = io.WriteString(w, r.URL.RequestURI())
	}))
	host := fmt.Sprintf("books.e2e.test:%d", server.Listener.Addr().(*net.TCPAddr).Port)
	origin := "https://" + host
	port := reserveLoopbackPort(t)
	// Keep authentication and address filters local to this named listener
	// while Reload replaces the core's global listener settings.
	writeTunnelTestFile(t, profile, fmt.Sprintf(`listeners:
  - name: books-e2e
    type: mixed
    listen: 127.0.0.1
    port: %d
    users: []
use-hosts: true
hosts:
  books.e2e.test: 127.0.0.1
tls:
  custom-certifactes:
    - |
%s
rules:
  - DOMAIN,books.e2e.test,DIRECT
  - MATCH,REJECT
`, port, indentYAMLBlock(upstreamCA, "      ")))

	surge := moduleInput{ID: "surge", Enabled: true, Source: fmt.Sprintf(`#!arguments=mode:local
[MITM]
hostname = %s
[Map Local]
/catalog$ data-type=json data="{"name":"Shelf # 2","ids":[2,3]}" status-code=202 header="X-Module: Surge" //!REQUIREMENT "'{{{mode}}}' == 'local'"
/pin$ data-type=text data="pinned"`, host)}
	const scriptURL = "https://fixtures.e2e.test/args.js"
	loon := moduleInput{ID: "loon", Enabled: true, URL: "https://fixtures.e2e.test/books.lpx",
		Scripts: map[string]string{scriptURL: `$done({body: JSON.stringify([$argument.active, $argument.count, $argument.tag])})`},
		Source: fmt.Sprintf(`[Argument]
active = switch,true
count = input,7,type=number
tag = input,"blue,green"
[MITM]
hostname = %s
[Rewrite]
response if (${active} == true) && ${url} ~= /catalog$/ then response.body.mock("json", '{"name":"Loon"}', 201) | response.header.set("X-Module", "Loon")
response if ${url} ~= /stats$/ then response.json.jq(`+"`del(.hidden)`"+`)
[Script]
http-response /params$ script-path=%s,argument=[{active},{count},{tag}],enable={active}`, host, scriptURL)}
	qx := moduleInput{ID: "qx", Enabled: true, Source: fmt.Sprintf(`hostname = %s
(?<=&page=)1[0-9](?=&) url 307 25
^https://books\.e2e\.test:\d+/archive/ url 302 %s/latest/
/headers$ url request-header (\r\n)User-Agent:.+(\r\n) request-header $1User-Agent: Reader$2
/headers$ url response-header \r\nCache-Control: no-store response-header Cache-Control: private`, host, origin)}
	stash := moduleInput{ID: "stash", Enabled: true, Source: fmt.Sprintf(`http:
  mitm: ['%s']
  url-rewrite:
    - '^https://books\.e2e\.test:\d+/legacy/ %s/v2/ transparent'`, host, origin)}
	save := func() {
		t.Helper()
		writeE2EModuleCatalog(t, catalog, surge, loon, qx, stash)
	}
	save()

	ca, err := EnsureMitmCertificate()
	if err != nil {
		t.Fatal(err)
	}
	pem, err := os.ReadFile(ca)
	roots := x509.NewCertPool()
	if err != nil || !roots.AppendCertsFromPEM(pem) {
		t.Fatalf("load temporary proxy CA: %v", err)
	}
	if err := Start(); err != nil {
		t.Fatal(err)
	}
	defer Stop()
	addr := fmt.Sprintf("127.0.0.1:%d", port)
	waitForTCPReady(t, addr, 5*time.Second)
	client := &http.Client{
		Timeout:       5 * time.Second,
		CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse },
		Transport: &http.Transport{
			Proxy:              http.ProxyURL(&url.URL{Scheme: "http", Host: addr}),
			TLSClientConfig:    &tls.Config{RootCAs: roots},
			DisableKeepAlives:  true, // Each request observes the latest catalog.
			DisableCompression: true, // Make User-Agent the first serialized field.
		},
	}
	get := func(path string, status int, body string, upstreamHits int32) http.Header {
		t.Helper()
		req, err := http.NewRequest(http.MethodGet, origin+path, nil)
		if err != nil {
			t.Fatal(err)
		}
		req.Header.Set("User-Agent", "Original")
		before := hits.Load()
		resp, err := client.Do(req)
		if err != nil {
			t.Fatal(err)
		}
		defer resp.Body.Close()
		data, err := io.ReadAll(resp.Body)
		if n := hits.Load() - before; err != nil || resp.StatusCode != status || string(data) != body || n != upstreamHits {
			t.Fatalf("%s: status %d, body %q, upstream hits %d, error %v; want %d, %q, %d hits", path, resp.StatusCode, data, n, err, status, body, upstreamHits)
		}
		return resp.Header
	}

	if h := get("/catalog", 202, `{"name":"Shelf # 2","ids":[2,3]}`, 0); h.Get("X-Module") != "Surge" {
		t.Fatalf("wrong first matching module: %v", h)
	}
	const page = "/search?q=red%20book&page=12&sort=asc"
	checkPageRedirect := func() {
		t.Helper()
		if h := get(page, 307, "", 0); h.Get("Location") != origin+"/search?q=red%20book&page=25&sort=asc" {
			t.Fatalf("QX substring redirect: %v", h)
		}
	}
	checkPageRedirect()
	if h := get("/archive/2?part=1", 302, "", 0); h.Get("Location") != origin+"/latest/2?part=1" {
		t.Fatalf("QX prefix redirect: %v", h)
	}
	if h := get("/headers", 200, "/headers", 1); h.Get("X-Seen-Agent") != "Reader" || h.Get("Cache-Control") != "private" {
		t.Fatalf("QX header edits: %v", h)
	}
	get("/legacy/books/42?tab=a%20b", 200, "/v2/books/42?tab=a%20b", 1)
	get("/stats", 200, `{"books":7}`, 1)
	get("/params", 200, `[true,7,"blue,green"]`, 1)

	// Both modules match /catalog. Turning off just the first rule must
	// expose the second one while leaving the rest of Surge in place.
	surge.Values = map[string]string{"mode": "remote"}
	save()
	if err := Reload(); err != nil {
		t.Fatal(err)
	}
	if h := get("/catalog", 201, `{"name":"Loon"}`, 0); h.Get("X-Module") != "Loon" {
		t.Fatalf("missing Loon mock header: %v", h)
	}
	get("/pin", 200, "pinned", 0)

	// The invalid replacement cannot revoke a working redirect or script.
	qx.Enabled = false
	loon.Scripts = nil
	save()
	if err := Reload(); err == nil || !strings.Contains(err.Error(), "missing script") {
		t.Fatalf("expected a missing script error, got %v", err)
	}
	checkPageRedirect()
	get("/params", 200, `[true,7,"blue,green"]`, 1)

	// Disable Loon's mock and script. Reload now succeeds without the
	// cache and all three requests must reach the original server.
	loon.Values = map[string]string{"active": "false"}
	save()
	if err := Reload(); err != nil {
		t.Fatal(err)
	}
	get("/params", 200, "/params", 1)
	get("/catalog", 200, "/catalog", 1)
	get(page, 200, page, 1)
}
