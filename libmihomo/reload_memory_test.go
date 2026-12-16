package libmihomo

import (
	"errors"
	"os"
	"os/exec"
	"path/filepath"
	"testing"

	C "github.com/metacubex/mihomo/constant"
	"github.com/metacubex/mihomo/tunnel"
)

func TestReloadRefusesBeforeApplyingCandidate(t *testing.T) {
	// A real Start/Stop touches process-wide caches, listeners, and goroutines.
	// Isolate the session just as the extension is isolated from the host.
	const child = "PROXYCAT_RELOAD_TEST_DIR"
	dir := os.Getenv(child)
	if dir == "" {
		cmd := exec.Command(os.Args[0], "-test.run=^TestReloadRefusesBeforeApplyingCandidate$")
		cmd.Env = append(os.Environ(), child+"="+t.TempDir(), "SKIP_SYSTEM_IPV6_CHECK=true")
		if out, err := cmd.CombinedOutput(); err != nil {
			t.Fatalf("reload session: %v\n%s", err, out)
		}
		return
	}
	SetHomeDir(dir)
	SetMemoryLimit(256 << 20)
	SetProfilesDir(dir)
	SetProfileIndexPath(filepath.Join(dir, "index.json"))
	SetRuntimeSettingsPath(filepath.Join(dir, "settings.json"))
	write := func(path, contents string) {
		t.Helper()
		if err := os.WriteFile(path, []byte(contents), 0600); err != nil {
			t.Fatal(err)
		}
	}
	write(settingsPath.Load(), `{"activeProfileID":"candidate"}`)
	write(profileIndexPath.Load(), `[{"id":"candidate","fileName":"candidate.yaml"}]`)
	path := filepath.Join(dir, "candidate.yaml")
	write(path, "rules: [\"MATCH,DIRECT\"]\n")
	var available int64
	guard := &reloadMemoryGuard{headroom: func() int64 { return available }}
	coreReloadGuard = guard
	if err := Start(); err != nil {
		t.Fatal(err)
	}
	defer Stop()
	guard.lastBuildBytes = 8 << 20
	write(path, "[invalid yaml")
	for _, headroom := range []int64{0, 5 << 20} {
		available = headroom
		if err := Reload(); !errors.Is(err, errReloadMemory) {
			t.Fatalf("headroom %d: got %v, want memory refusal before YAML decode", available, err)
		}
		if !started.Load() || guard.lastBuildBytes != 8<<20 || len(tunnel.Rules()) != 1 || tunnel.Rules()[0].Adapter() != "DIRECT" {
			t.Fatal("a refused reload changed the running session")
		}
	}
	checkCommandReloadMemoryRefusal(t)
	available = 20 << 20
	if err := os.Truncate(path, 4<<20); err != nil {
		t.Fatal(err)
	}
	if err := Reload(); !errors.Is(err, errReloadMemory) {
		t.Fatalf("oversized candidate: got %v, want memory refusal", err)
	}
	write(path, "[invalid yaml")
	if err := Reload(); err == nil || errors.Is(err, errReloadMemory) {
		t.Fatalf("small candidate with room: got %v, want YAML error", err)
	}

	const url = "https://example.invalid/rules"
	cached := C.Path.GetPathByHash("rules", url)
	if err := os.MkdirAll(filepath.Dir(cached), 0700); err != nil {
		t.Fatal(err)
	}
	write(cached, "")
	if err := os.Truncate(cached, 8<<20); err != nil {
		t.Fatal(err)
	}
	write(path, "rule-providers:\n  example:\n    type: http\n    behavior: domain\n    url: "+url+"\nrules:\n  - DELIBERATELY-INVALID\n")
	if err := Reload(); !errors.Is(err, errReloadMemory) {
		t.Fatalf("large cached provider: got %v, want memory refusal before building rules", err)
	}
	if len(tunnel.Rules()) != 1 || tunnel.Rules()[0].Adapter() != "DIRECT" {
		t.Fatal("provider refusal displaced the active rules")
	}
	write(path, "rules: [\"MATCH,REJECT\"]\n")
	catalog := filepath.Join(dir, "modules.json")
	write(catalog, "[invalid")
	if err := os.Truncate(catalog, 2<<20); err != nil {
		t.Fatal(err)
	}
	SetModuleFilePath(catalog)
	if err := Reload(); !errors.Is(err, errReloadMemory) {
		t.Fatalf("large catalog: got %v, want refusal before decoding", err)
	}
	if len(tunnel.Rules()) != 1 || tunnel.Rules()[0].Adapter() != "DIRECT" {
		t.Fatal("catalog refusal displaced the active rules")
	}
	write(catalog, "[]")
	checkWebReload(t, &available, dir)
	write(path, "rules: [\"MATCH,REJECT\"]\n")
	if err := Reload(); err != nil {
		t.Fatal(err)
	}
	if len(tunnel.Rules()) != 1 || tunnel.Rules()[0].Adapter() != "REJECT" {
		t.Fatal("the session did not apply a later reload with enough memory")
	}
}

func TestReloadResamplesAfterReclaim(t *testing.T) {
	readings := []int64{1, 20 << 20}
	guard := reloadMemoryGuard{headroom: func() int64 {
		n := readings[0]
		readings = readings[1:]
		return n
	}}
	if err := guard.check(100, 0); err != nil {
		t.Fatal(err)
	}
}
