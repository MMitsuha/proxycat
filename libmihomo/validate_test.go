package libmihomo

import (
	"errors"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
)

func TestValidateKeepsFakeIPCacheInMemory(t *testing.T) {
	// mihomo initializes its cache once per process. Give validation the
	// same fresh process it would have when the host app launches.
	const childHome = "PROXYCAT_TEST_VALIDATE_HOME"
	dir := os.Getenv(childHome)
	if dir == "" {
		cmd := exec.Command(os.Args[0], "-test.run=^TestValidateKeepsFakeIPCacheInMemory$")
		cmd.Env = append(os.Environ(), childHome+"="+t.TempDir())
		if output, err := cmd.CombinedOutput(); err != nil {
			t.Fatalf("validation subprocess: %v\n%s", err, output)
		}
		return
	}

	SetHomeDir(dir)
	const profile = `profile:
  store-fake-ip: true
dns:
  enable: true
  enhanced-mode: fake-ip
  fake-ip-range: 198.18.0.1/16
  nameserver: [127.0.0.1]
`
	if err := Validate([]byte(profile)); err != nil {
		t.Fatal(err)
	}
	// A /31 is a valid prefix but too small for a fake-IP pool. This
	// catches accidentally bypassing fake-IP validation altogether.
	if err := Validate([]byte(strings.Replace(profile, "/16", "/31", 1))); err == nil {
		t.Error("accepted an unusable fake-IP pool")
	}
	if _, err := os.Stat(filepath.Join(dir, "cache.db")); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("validation should leave cache.db absent, stat error = %v", err)
	}
}

func TestInvalidGroupFilterDoesNotAbortValidationOrReload(t *testing.T) {
	for _, field := range []string{"filter", "exclude-filter"} {
		t.Run(field, func(t *testing.T) {
			data := []byte("proxy-groups:\n  - name: group\n    type: select\n    proxies: [DIRECT]\n    " + field + ": 'ok`['\n")
			if err := Validate(data); err == nil {
				t.Fatal("accepted invalid group regexp")
			}
			profile, err := decodeMobileProfile(data)
			if err != nil {
				t.Fatal(err)
			}
			if _, err := parseReloadCandidate(profile.RawConfig, len(data), "p"); err == nil {
				t.Fatal("accepted invalid group regexp on reload")
			}
			if err := Validate([]byte(strings.Replace(string(data), "['", "valid'", 1))); err != nil {
				t.Fatalf("valid filter rejected after error: %v", err)
			}
		})
	}
}

func TestHealthCheckFilterValidation(t *testing.T) {
	const profile = `proxy-providers:
  local:
    type: inline
    payload:
      - {name: local-direct, type: direct}
proxy-groups:
  - name: test
    type: url-test
    use: [local]
    url: http://127.0.0.1:1/
    filter: 'PATTERN'
rules: [ 'MATCH,DIRECT' ]
`
	for _, pattern := range []string{`local\ `, "first`local\\ `last"} {
		data := []byte(strings.Replace(profile, "PATTERN", pattern, 1))
		if err := Validate(data); err == nil || !strings.Contains(err.Error(), "filter") {
			t.Errorf("validation accepted unsafe health check filter %q or returned unrelated error: %v", pattern, err)
		}
		p, err := decodeMobileProfile(data)
		if err != nil {
			t.Fatal(err)
		}
		if _, err := parseReloadCandidate(p.RawConfig, len(data), "p"); err == nil || !strings.Contains(err.Error(), "filter") {
			t.Errorf("reload of %q returned %v", pattern, err)
		}
	}
	// Inline flags and capture numbers must stay local to each expression.
	valid := []byte(strings.Replace(profile, "PATTERN", "(?i)absent`^other$", 1))
	if err := Validate(valid); err != nil {
		t.Fatal(err)
	}
	p, err := decodeMobileProfile(valid)
	if err != nil {
		t.Fatal(err)
	}
	cfg, err := parseReloadCandidate(p.RawConfig, len(valid), "p")
	if err != nil {
		t.Fatal(err)
	}
	cfg.Providers["local"].HealthCheck()
}
