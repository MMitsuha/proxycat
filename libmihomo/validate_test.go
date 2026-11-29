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
