package libmihomo

import (
	"context"
	"errors"
	"fmt"
	"io"
	"net/http"
	"sync"

	"github.com/metacubex/mihomo/config"
	"github.com/metacubex/mihomo/hub/executor"
	"github.com/metacubex/mihomo/hub/route"
)

// Controller uploads share the reload memory budget, but a blocked upload
// must not prevent a native reload or shutdown from taking startMu.
var controllerUploadMu sync.Mutex

// Both entry points have decoded the YAML once at this point. Provider
// payloads and rule matchers have yet to be built.
func parseReloadCandidate(raw *config.RawConfig, profileBytes int) (*config.Config, error) {
	if guard := activeReloadGuard(); guard != nil {
		if err := guard.check(int64(profileBytes), cachedProviderBytes(raw)); err != nil {
			return nil, err
		}
	}
	modules, err := loadModuleCatalog(moduleFilePath.Load(), raw)
	if err != nil {
		return nil, err
	}
	cfg, err := config.ParseRawConfig(raw)
	if err != nil {
		return nil, err
	}
	if err := cfg.ApplyMitmModules(modules); err != nil {
		return nil, err
	}
	return cfg, nil
}

func reloadFromController(ctx context.Context, body io.Reader, contentLength int64, force bool) (int, error) {
	controllerUploadMu.Lock()
	defer controllerUploadMu.Unlock()

	startMu.Lock()
	if !started.Load() || ctx.Err() != nil {
		startMu.Unlock()
		return http.StatusServiceUnavailable, errMihomoNotStarted
	}
	generation := startGeneration
	guard := coreReloadGuard
	var before, maxBody int64
	var limited *io.LimitedReader
	if guard != nil {
		before = MemoryUsage()
		// Bound declared and chunked inputs before the JSON decoder allocates.
		const jsonCostFactor = 4
		available, err := guard.availableFor(float64(max(0, contentLength)) * jsonCostFactor)
		if err != nil {
			startMu.Unlock()
			return http.StatusInsufficientStorage, err
		}
		maxBody = (available - reloadReserveBytes) / jsonCostFactor
		limited = &io.LimitedReader{R: body, N: maxBody + 1}
		body = limited
	}
	startMu.Unlock()

	path, payload, err := route.ReadConfigReload(body)
	if limited != nil && limited.N == 0 {
		return http.StatusInsufficientStorage, fmt.Errorf("%w (controller request exceeds %d bytes)", errReloadMemory, maxBody)
	}
	if err != nil {
		return http.StatusBadRequest, err
	}
	startMu.Lock()
	defer startMu.Unlock()
	if !started.Load() || startGeneration != generation || ctx.Err() != nil {
		return http.StatusServiceUnavailable, errMihomoNotStarted
	}
	path, payload, err = route.ResolveConfigReload(path, payload)
	if err != nil {
		return http.StatusBadRequest, err
	}

	settings := loadSettings()
	applyTunnelPolicy := pendingFd > 0 || runningSession != nil
	err = buildAndApplyConfig(before, func() (*config.Config, error) {
		var yaml []byte
		if payload != "" {
			if guard != nil {
				if err := guard.check(int64(len(payload)), 0); err != nil {
					return nil, err
				}
			}
			yaml = []byte(payload)
		} else {
			data, err := readProfileYAML(path)
			if err != nil {
				return nil, err
			}
			if len(data) == 0 {
				return nil, fmt.Errorf("configuration file %s is empty", path)
			}
			yaml = data
		}
		profile, err := decodeMobileProfile(yaml)
		if err != nil {
			return nil, err
		}
		if applyTunnelPolicy {
			return prepareProfileConfig(profile, len(yaml), settings)
		}
		return parseReloadCandidate(profile.RawConfig, len(yaml))
	}, func(cfg *config.Config) error {
		executor.ApplyConfig(cfg, force)
		return nil
	})
	if errors.Is(err, errReloadMemory) {
		return http.StatusInsufficientStorage, err
	}
	if errors.Is(err, errTunNeedsReconnect) || errors.Is(err, errRoutesNeedReconnect) {
		return http.StatusConflict, err
	}
	if err != nil {
		return http.StatusBadRequest, err
	}
	return http.StatusNoContent, nil
}
