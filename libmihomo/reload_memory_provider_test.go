package libmihomo

import (
	"fmt"
	"os"
	"path/filepath"
	"testing"

	C "github.com/metacubex/mihomo/constant"
)

func TestCachedProviderBytesUsesCoreNumericPaths(t *testing.T) {
	oldHome := C.Path.HomeDir()
	dir := t.TempDir()
	C.SetHomeDir(dir)
	t.Cleanup(func() { C.SetHomeDir(oldHome) })

	for _, tc := range []struct {
		name, kind, fields, cachePath string
	}{
		{"signed file path", "rule", "type: file, path: -17", filepath.Join(dir, "-17")},
		{"unsigned explicit HTTP path", "proxy", "type: http, url: https://example.invalid, PATH: 18446744073709551615", filepath.Join(dir, "18446744073709551615")},
		{"float file path", "rule", "type: file, path: 1.5", filepath.Join(dir, "1.5E+00")},
		{"numeric URL cache key", "proxy", "type: http, url: 42", C.Path.GetPathByHash("proxies", "42")},
	} {
		t.Run(tc.name, func(t *testing.T) {
			if err := os.MkdirAll(filepath.Dir(tc.cachePath), 0700); err != nil {
				t.Fatal(err)
			}
			if err := os.WriteFile(tc.cachePath, []byte("payload"), 0600); err != nil {
				t.Fatal(err)
			}
			yaml := fmt.Sprintf("%s-providers:\n  example: {%s}\n", tc.kind, tc.fields)
			profile, err := decodeMobileProfile([]byte(yaml))
			if err != nil {
				t.Fatal(err)
			}
			if got := cachedProviderBytes(profile.RawConfig); got != 7 {
				t.Fatalf("provider cache size = %d, want 7", got)
			}
		})
	}
}
