package libmihomo

import (
	"errors"
	"fmt"
	"io"
	"math"
	"os"
	"runtime"
	"runtime/debug"

	"github.com/metacubex/mihomo/common/structure"
	"github.com/metacubex/mihomo/config"
	C "github.com/metacubex/mihomo/constant"
	"github.com/metacubex/mihomo/hub/route"
)

var errReloadMemory = errors.New("insufficient memory to reload the profile")

// Start, Reload, and Stop own these readings under startMu.
var coreReloadGuard *reloadMemoryGuard

type reloadMemoryGuard struct {
	headroom       func() int64
	lastBuildBytes int64
}

func init() {
	if runtime.GOOS == "ios" {
		coreReloadGuard = &reloadMemoryGuard{headroom: reloadHeadroom}
		route.SetConfigReloadHandler(reloadFromController)
	}
}

func activeReloadGuard() *reloadMemoryGuard {
	if started.Load() {
		return coreReloadGuard
	}
	return nil
}

func reloadHeadroom() int64 {
	if available := readSystemHeadroom(); available >= 0 {
		return available
	}
	// Fall back to the policy configured at tunnel start when the OS cannot
	// report a process allowance (e.g. Simulator). Avoid allocating on an
	// unknown budget if neither reading is usable.
	budget, footprint := memBudget.Load(), MemoryUsage()
	if footprint <= 0 {
		return 0
	}
	return max(0, budget-footprint)
}

func (g *reloadMemoryGuard) check(profileBytes, providerBytes int64) error {
	// Estimate transient expansion into YAML nodes, adapters, and provider
	// rules. Use the last successful build's observed footprint increase as
	// a floor for costs that input sizes omit, such as geodata. Leave 2 MiB
	// for concurrent packet traffic. These are advisory estimates.
	inputCost := 12*float64(profileBytes) + 6*float64(providerBytes)
	_, err := g.availableFor(inputCost)
	return err
}

const reloadReserveBytes = 2 << 20

func (g *reloadMemoryGuard) availableFor(inputCost float64) (int64, error) {
	needed := reloadReserveBytes + max(float64(g.lastBuildBytes), inputCost)
	available := g.headroom()
	if float64(available) < needed {
		debug.FreeOSMemory()
		available = g.headroom()
		if float64(available) < needed {
			return available, fmt.Errorf("%w (need about %.1f MiB, have %.1f MiB). The current configuration is still active", errReloadMemory, needed/(1<<20), float64(available)/(1<<20))
		}
	}
	return available, nil
}

// Open and stat the same file descriptor that we will read. An atomic profile
// replacement between stat and read cannot swap in an unchecked larger file.
func readProfileYAML(path string) ([]byte, error) {
	guard := activeReloadGuard()
	if guard == nil {
		return os.ReadFile(path)
	}
	f, err := os.Open(path)
	if err != nil {
		return nil, err
	}
	defer f.Close()
	info, err := f.Stat()
	if err != nil {
		return nil, err
	}
	if !info.Mode().IsRegular() {
		return nil, fmt.Errorf("expected a regular profile file")
	}
	if err := guard.check(info.Size(), 0); err != nil {
		return nil, err
	}
	// The host writes atomically. Reject an unexpected in-place size change
	// instead of growing the allocation beyond the estimate or using a prefix.
	data := make([]byte, info.Size()+1)
	n, err := io.ReadFull(f, data)
	if err != nil && err != io.ErrUnexpectedEOF && err != io.EOF {
		return nil, err
	}
	if int64(n) != info.Size() {
		return nil, fmt.Errorf("profile size changed while reading")
	}
	return data[:n], nil
}

// Stat provider caches before ParseRawConfig starts constructing the new core.
// Inline payloads are already counted as profile bytes. An uncached remote
// provider has no known local size, and the preflight does not fetch it.
func cachedProviderBytes(raw *config.RawConfig) int64 {
	decoder := structure.NewDecoder(structure.Option{TagName: "provider", WeaklyTypedInput: true})
	var total int64
	add := func(kind string, providers map[string]map[string]any) {
		for _, provider := range providers {
			// Decode only the vehicle fields using the provider parser's
			// casing and scalar conversion rules. Leave payloads untouched.
			var source struct {
				Type string `provider:"type"`
				Path string `provider:"path,omitempty"`
				URL  string `provider:"url,omitempty"`
			}
			if decoder.Decode(provider, &source) != nil || (source.Type != "file" && source.Type != "http") {
				continue
			}
			path := C.Path.Resolve(source.Path)
			if source.Type == "http" && source.Path == "" {
				path = C.Path.GetPathByHash(kind, source.URL)
			}
			if !C.Path.IsSafePath(path) {
				continue
			}
			if fi, err := os.Stat(path); err == nil && fi.Mode().IsRegular() {
				total += min(fi.Size(), math.MaxInt64-total)
			}
		}
	}
	add("proxies", raw.ProxyProvider)
	add("rules", raw.RuleProvider)
	return total
}
