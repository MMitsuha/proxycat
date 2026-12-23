package libmihomo

import (
	"crypto/sha256"
	"encoding/json"
	"fmt"
	"path/filepath"

	"github.com/metacubex/mihomo/common/structure"
	"github.com/metacubex/mihomo/config"
	C "github.com/metacubex/mihomo/constant"
)

// Match mihomo's case-insensitive keys and scalar conversions without
// decoding the potentially large inline payload a second time.
type providerSource struct {
	Type   string              `provider:"type"`
	Path   string              `provider:"path,omitempty"`
	URL    string              `provider:"url,omitempty"`
	Header map[string][]string `provider:"header,omitempty"`
}

// All profiles share one working directory. Mihomo trusts an existing file
// before consulting the URL, so a template's path alone cannot identify a
// download. Change only the decoded runtime config, before memory preflight.
func scopeProviderCaches(raw *config.RawConfig, profileID string) {
	decoder := structure.NewDecoder(structure.Option{TagName: "provider", WeaklyTypedInput: true})
	scope := func(kind string, providers map[string]map[string]any) {
		for name, provider := range providers {
			var source providerSource
			if decoder.Decode(provider, &source) != nil || source.Type != "http" {
				continue
			}
			if source.Path == "" && len(source.Header) == 0 {
				continue // The core already keys these downloads by kind and URL.
			}
			if source.Path != "" && !C.Path.IsSafePath(C.Path.Resolve(source.Path)) {
				continue // Let the core reject the original unsafe path.
			}
			// JSON sorts header keys. Keep URLs and header values out of filenames.
			key, _ := json.Marshal([]any{profileID, name, source.Path, source.URL, source.Header})
			provider["path"] = filepath.Join("provider-cache", kind, fmt.Sprintf("%x", sha256.Sum256(key)))
		}
	}
	scope("proxies", raw.ProxyProvider)
	scope("rules", raw.RuleProvider)
}
