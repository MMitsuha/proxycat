package libmihomo

import (
	"errors"
	"fmt"
	"io"
	"net/http"

	"github.com/metacubex/mihomo/config"
	"github.com/metacubex/mihomo/hub/executor"
	"github.com/metacubex/mihomo/hub/route"
)

// Both entry points have decoded the YAML once at this point. Provider
// payloads and rule matchers have yet to be built.
func parseReloadCandidate(raw *config.RawConfig, profileBytes int) (*config.Config, error) {
	if guard := activeReloadGuard(); guard != nil {
		if err := guard.check(int64(profileBytes), cachedProviderBytes(raw)); err != nil {
			return nil, err
		}
	}
	return config.ParseRawConfig(raw)
}

func reloadFromController(body io.Reader, contentLength int64, force bool) (int, error) {
	startMu.Lock()
	defer startMu.Unlock()
	if !started.Load() {
		return http.StatusServiceUnavailable, errMihomoNotStarted
	}
	guard := coreReloadGuard
	before := MemoryUsage()
	// The JSON decoder buffers the input and materializes the payload string.
	// Bound both declared and chunked requests before either allocation.
	const jsonCostFactor = 4
	available, err := guard.availableFor(float64(max(0, contentLength)) * jsonCostFactor)
	if err != nil {
		return http.StatusInsufficientStorage, err
	}
	maxBody := (available - reloadReserveBytes) / jsonCostFactor
	limited := &io.LimitedReader{R: body, N: maxBody + 1}
	path, payload, err := route.DecodeConfigReload(limited)
	if limited.N == 0 {
		return http.StatusInsufficientStorage, fmt.Errorf("%w (controller request exceeds %d bytes)", errReloadMemory, maxBody)
	}
	if err != nil {
		return http.StatusBadRequest, err
	}

	err = buildAndApplyConfig(before, func() (*config.Config, error) {
		var yaml []byte
		if payload != "" {
			if err := guard.check(int64(len(payload)), 0); err != nil {
				return nil, err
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
		settings := loadSettings()
		if err := profile.checkSessionRoutes(settings); err != nil {
			return nil, err
		}
		if runningSession != nil {
			return prepareDecodedConfig(profile.RawConfig, len(yaml), settings)
		}
		return parseReloadCandidate(profile.RawConfig, len(yaml))
	}, func(cfg *config.Config) {
		executor.ApplyConfig(cfg, force)
	})
	if errors.Is(err, errReloadMemory) {
		return http.StatusInsufficientStorage, err
	}
	if err != nil {
		return http.StatusBadRequest, err
	}
	return http.StatusNoContent, nil
}
