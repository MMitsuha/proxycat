package libmihomo

import (
	"slices"
	"testing"

	"github.com/metacubex/mihomo/config"
)

func TestModuleInferredPlainHTTP(t *testing.T) {
	const url = "https://files.example.test/news.js"
	for _, source := range []string{
		`[Script]
News = type=http-response,pattern=^http:\/\/news\.example\.test:8080\/app\/v1\.json,script-path=` + url,
		`[Script]
http-response ^http:\/\/news\.example\.test:8080\/app\/v1\.json script-path=` + url + `, tag=News`,
		`^http:\/\/news\.example\.test:8080\/app\/v1\.json url script-response-body ` + url,
	} {
		in := moduleInput{Source: source, AutoQUIC: true}
		preview, _, err := compileModule(in)
		if err != nil || !slices.Equal(preview.ScriptURLs, []string{url}) {
			t.Fatalf("preview %+v: %v", preview, err)
		}
		in.Scripts = map[string]string{url: "$done({})"}
		_, scopes, err := compileModule(in)
		if err != nil || len(scopes) != 1 {
			t.Fatalf("scopes %+v: %v", scopes, err)
		}
		cfg := new(config.Config)
		if err := cfg.ApplyMitmModules(scopes); err != nil {
			t.Fatal(err)
		}
		layer := cfg.Mitm.Layers[0]
		if !layer.HTTPOnly || !slices.Equal(layer.Ports, []uint16{8080}) || !slices.Equal(layer.Domain, []string{"news.example.test"}) {
			t.Fatalf("unexpected scope: %+v", layer)
		}
	}
}

func TestModuleInferredHTTPBeforeFileDownload(t *testing.T) {
	const asset = "https://cdn.example.test/data"
	const pattern = "^http://news\\.example\\.test/picture"
	for _, source := range []string{
		"[Map Local]\n" + pattern + " data-type=file, data=" + asset,
		pattern + " url echo-response text/plain echo-response " + asset,
		"[Body Rewrite]\nhttp-response-jq " + pattern + " jq-path=" + asset,
	} {
		in := moduleInput{Source: source}
		preview, _, err := compileModule(in)
		if err != nil || !slices.Equal(preview.FileURLs, []string{asset}) {
			t.Fatalf("discovery for %q: %+v, %v", source, preview, err)
		}
		in.Files = map[string][]byte{asset: []byte(".")}
		_, scopes, err := compileModule(in)
		if err != nil || len(scopes) != 1 || !scopes[0].HTTPOnly || !slices.Equal(scopes[0].Domain, []string{"news.example.test"}) {
			t.Fatalf("cached %q: %+v, %v", source, scopes, err)
		}
	}
	mixed := pattern + " url reject\n[Map Local]\n^https://other\\.example\\.test/ data-type=file, data=" + asset
	if _, _, err := compileModule(moduleInput{Source: mixed}); err == nil {
		t.Fatal("unresolved HTTPS file rule allowed implicit scope")
	}
}

func TestModulePlainHTTPDoesNotExpandScope(t *testing.T) {
	for _, pattern := range []string{
		`http://news\.example\.test/`, `^https://news\.example\.test/`, `^https?://news\.example\.test/`, `^http://news.example.test/`,
		`^http://news\.example\.test`, `^http://news\.example\.test/?`, `^http://news\.example\.test/|.*`,
		`^http://news\.example\.test:0/`, `^http://news\.example\.test:65536/`, `^http://news\.example\.test:443/`,
		`^http://news\.example\.test@other\.example\.test/`, `^http://(a|b)\.test/`, `^http://127\.0\.0\.1/`,
	} {
		if _, _, err := compileModule(moduleInput{Source: pattern + " url reject"}); err == nil {
			t.Errorf("inferred %q", pattern)
		}
	}
	const valid = `^http://news\.example\.test/app url reject`
	for _, prefix := range []string{"hostname = *\n", "hostname = -news.example.test\n", "^https://other\\.test/ url reject\n"} {
		if _, _, err := compileModule(moduleInput{Source: prefix + valid}); err == nil {
			t.Errorf("expanded %q", prefix)
		}
	}
	_, scopes, err := compileModule(moduleInput{Source: valid})
	if err != nil || len(scopes) != 1 || !scopes[0].HTTPOnly || !slices.Equal(scopes[0].Ports, []uint16{80}) {
		t.Fatalf("port 80: %+v, %v", scopes, err)
	}
}
