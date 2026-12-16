package libmihomo

import (
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/metacubex/mihomo/config"
)

// Exercise the catalog reader independently of the size of a user's scripts.
// Disabled modules can own shared scripts, but their other resources should
// not be kept alive while later modules compile.
func BenchmarkModuleCatalogResources(b *testing.B) {
	records := make([]moduleInput, 48)
	for i := range records {
		records[i] = moduleInput{
			Source:  "mitm:\n  domain: [bench.example.org]\n  rules: [{url: '^https://bench', action: reject}]",
			Enabled: i%2 == 0,
			Files:   map[string][]byte{"https://bench.example.org/data": make([]byte, 48<<10)},
		}
	}
	path := filepath.Join(b.TempDir(), "modules.json")
	data, err := json.Marshal(records)
	if err != nil {
		b.Fatal(err)
	}
	if err := os.WriteFile(path, data, 0600); err != nil {
		b.Fatal(err)
	}
	b.ReportAllocs()
	for b.Loop() {
		modules, err := loadModuleCatalog(path, new(config.RawConfig), 0)
		if err != nil || len(modules) != 24 {
			b.Fatalf("loaded %d modules: %v", len(modules), err)
		}
	}
}

// Feed the same 100 URL patterns to the app's offline preview entry point.
// Fixture generation and verification are outside the measured loop.
func BenchmarkModulePreview(b *testing.B) {
	for _, tc := range []struct{ format, header, rule string }{
		{"ProxyCat", "mitm:\n  domain: [bench.example.org]\n  ports: [443]\n  rules:\n", "    - {url: '%s', action: reject}\n"},
		{"Surge", "[MITM]\nhostname = bench.example.org\n[URL Rewrite]\n", "%s - reject\n"},
		{"Loon", "[MITM]\nhostname = bench.example.org\n[Rewrite]\n", "%s reject\n"},
		{"Quantumult X", "hostname = bench.example.org\n", "%s url reject\n"},
		{"Stash", "http:\n  mitm: [bench.example.org]\n  url-rewrite:\n", "    - '%s - reject'\n"},
	} {
		b.Run(tc.format, func(b *testing.B) {
			var source strings.Builder
			source.WriteString(tc.header)
			for i := range 100 {
				fmt.Fprintf(&source, tc.rule, fmt.Sprintf("^https://bench[.]example[.]org/items/%04d$", i))
			}
			input := moduleInput{Source: source.String(), AutoQUIC: true}
			out, scopes, err := compileModule(input)
			if err != nil || out.Format != tc.format || len(out.Warnings) != 0 || len(scopes) != 1 || len(scopes[0].Rules) != 100 {
				b.Fatalf("invalid %s fixture: %v, %v", tc.format, err, out.Warnings)
			}
			data, err := json.Marshal(input)
			if err != nil {
				b.Fatal(err)
			}
			record := string(data)
			var result string
			for b.Loop() {
				result = CompileModule(record)
			}
			var preview moduleOutput
			if err := json.Unmarshal([]byte(result), &preview); err != nil || preview.Error != "" || preview.Format != tc.format {
				b.Fatalf("preview failed: %v, %s", err, preview.Error)
			}
		})
	}
}

// Optional user-supplied offline catalog. Reading the file is timed; applying
// to a fresh Config compiles jobs and rewrites without starting the tunnel.
func BenchmarkModuleCatalog(b *testing.B) {
	path := os.Getenv("PROXYCAT_BENCH_CATALOG")
	if path == "" {
		b.Skip("set PROXYCAT_BENCH_CATALOG to a local modules.json with cached resources")
	}
	for b.Loop() {
		raw := new(config.RawConfig)
		modules, err := loadModuleCatalog(path, raw, 0)
		if err != nil {
			b.Fatal(err)
		}
		cfg := new(config.Config)
		if err := cfg.ApplyMitmModules(modules); err != nil {
			b.Fatal(err)
		}
		if cfg.Mitm == nil && len(raw.Rule) == 0 && len(raw.Hosts) == 0 {
			b.Fatal("no enabled modules with executable rules or tasks")
		}
	}
}
