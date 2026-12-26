package libmihomo

import (
	"errors"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"sync"
	"syscall"
	"testing"
	"time"

	"github.com/metacubex/bbolt"
	"github.com/metacubex/mihomo/component/profile/cachefile"
)

func TestTunnelCacheOwnership(t *testing.T) {
	const env = "PROXYCAT_CACHE_TEST_HOME"
	home := os.Getenv(env)
	if home == "" {
		// App Group paths can exceed the Darwin socket path limit.
		home = filepath.Join(t.TempDir(), strings.Repeat("a", 110), "Working")
		if err := os.MkdirAll(home, 0700); err != nil {
			t.Fatal(err)
		}
		// Process death must release ownership without explicit cleanup.
		for _, mode := range []string{"write", "read"} {
			cmd := exec.Command(os.Args[0], "-test.run=^TestTunnelCacheOwnership$")
			cmd.Env = append(os.Environ(), env+"="+home, "PROXYCAT_CACHE_TEST_MODE="+mode)
			if output, err := cmd.CombinedOutput(); err != nil {
				t.Fatalf("%s: %v\n%s", mode, err, output)
			}
		}
		return
	}
	SetHomeDir(home)
	if os.Getenv("PROXYCAT_CACHE_TEST_MODE") == "compete" {
		if err := prepareTunnelCache(home); !errors.Is(err, syscall.EBUSY) {
			t.Fatalf("competing provider got %v", err)
		}
		return
	}
	if err := prepareTunnelCache(home); err != nil {
		t.Fatal(err)
	}
	cmd := exec.Command(os.Args[0], "-test.run=^TestTunnelCacheOwnership$")
	cmd.Env = append(os.Environ(), "PROXYCAT_CACHE_TEST_MODE=compete")
	if output, err := cmd.CombinedOutput(); err != nil {
		t.Fatalf("second writer: %v\n%s", err, output)
	}
	cache := cachefile.Cache()
	if os.Getenv("PROXYCAT_CACHE_TEST_MODE") == "write" {
		cache.SetStorage("test", []byte("value"))
	}
	if value := string(cache.GetStorage("test")); value != "value" {
		t.Fatalf("stored value = %q", value)
	}
}

func TestTunnelCacheSession(t *testing.T) {
	const env = "PROXYCAT_CACHE_HANDOFF"
	if home := os.Getenv(env); home != "" {
		SetHomeDir(home)
		if err := prepareTunnelCache(home); err != nil {
			t.Fatalf("new provider refused: %v", err)
		}
		if value := string(cachefile.Cache().GetStorage("new")); value != "state" {
			t.Fatalf("new process read %q, want state", value)
		}
		return
	}
	profile := tunnelTestSession(t)
	if profile == "" {
		return
	}
	home := filepath.Join(filepath.Dir(profile), "Working")
	if err := os.Mkdir(home, 0700); err != nil {
		t.Fatal(err)
	}
	SetHomeDir(home)
	path := filepath.Join(home, "cache.db")
	start := func() {
		t.Helper()
		if err := prepareTunnelCache(home); err != nil {
			t.Fatal(err)
		}
		if err := Start(); err != nil {
			t.Fatal(err)
		}
	}
	start()
	cache := cachefile.Cache()
	cache.SetStorage("old", []byte("obsolete"))
	// A client that knows nothing about our FIFO must still be excluded
	// while a transaction is using the database.
	if err := cache.DB.View(func(*bbolt.Tx) error {
		db, err := bbolt.Open(path, 0600, &bbolt.Options{Timeout: 100 * time.Millisecond})
		if err == nil {
			db.Close()
			t.Error("second direct writer opened an active database")
		} else if !errors.Is(err, bbolt.ErrTimeout) {
			t.Error(err)
		}
		return nil
	}); err != nil {
		t.Fatal(err)
	}
	// The host's Clear Cache command can unlink the live database.
	if err := os.Remove(path); err != nil {
		t.Fatal(err)
	}
	Stop()
	start()
	if err := cache.DB.Update(func(*bbolt.Tx) error { return nil }); !errors.Is(err, bbolt.ErrDatabaseNotOpen) {
		t.Errorf("stale worker can access new session: %v", err)
	}
	if v := cachefile.Cache().GetStorage("old"); v != nil {
		t.Errorf("stale data survived clear: %q", v)
	}
	cachefile.Cache().SetStorage("new", []byte("state"))
	if _, err := os.Stat(path); err != nil {
		t.Error(err)
	}
	Stop()
	Stop()
	cmd := exec.Command(os.Args[0], "-test.run=^TestTunnelCacheSession$")
	cmd.Env = append(os.Environ(), env+"="+home)
	if output, err := cmd.CombinedOutput(); err != nil {
		t.Fatalf("handoff: %v\n%s", err, output)
	}
}

func TestTunnelCacheSleepAndFailedStart(t *testing.T) {
	profile := tunnelTestSession(t)
	if profile == "" {
		return
	}
	home := filepath.Join(filepath.Dir(profile), "Working")
	if err := os.Mkdir(home, 0700); err != nil {
		t.Fatal(err)
	}
	SetHomeDir(home)
	path := filepath.Join(home, "cache.db")
	checkUnlocked := func(path string) {
		t.Helper()
		f, err := os.Open(path)
		if err != nil {
			t.Fatal(err)
		}
		defer f.Close()
		if err := syscall.Flock(int(f.Fd()), syscall.LOCK_EX|syscall.LOCK_NB); err != nil {
			t.Errorf("%s still locked: %v", path, err)
		}
	}
	writeTunnelTestFile(t, profile, "rules: [")
	if err := prepareTunnelCache(home); err != nil {
		t.Fatal(err)
	}
	if err := Start(); err == nil {
		t.Fatal("bad profile started")
	}
	checkUnlocked(path)
	owner, err := claimCache(filepath.Dir(home))
	if err != nil {
		t.Fatalf("failed start kept ownership: %v", err)
	}
	owner.Close()
	writeTunnelTestFile(t, profile, "rules: ['MATCH,DIRECT']\n")
	if err := prepareTunnelCache(home); err != nil {
		t.Fatal(err)
	}
	if err := Start(); err != nil {
		t.Fatal(err)
	}
	defer Stop()
	checkUnlocked(filepath.Join(filepath.Dir(home), ".cache-gate"))
	cache := cachefile.Cache()
	cache.SetStorage("test", []byte("awake"))
	SetTunnelCacheSleeping(true)
	checkUnlocked(path)
	if got := string(cache.GetStorage("test")); got != "awake" {
		t.Fatalf("read during sleep = %q", got)
	}
	cache.SetStorage("test", []byte("sleeping"))
	checkUnlocked(path)
	if owner, err := claimCache(filepath.Dir(home)); !errors.Is(err, syscall.EBUSY) {
		if owner != nil {
			owner.Close()
		}
		t.Fatalf("sleep lost tunnel ownership: %v", err)
	}
	SetTunnelCacheSleeping(false)
	if got := string(cache.GetStorage("test")); got != "sleeping" {
		t.Fatalf("read after wake = %q", got)
	}
	// Exercise concurrent lazy open, timer expiry, and transitions back
	// to transaction-scoped handles. No writes may be lost on close.
	var workers sync.WaitGroup
	for _, key := range []string{"a", "b", "c"} {
		workers.Go(func() {
			for range 8 {
				cache.SetStorage(key, []byte(key))
				if string(cache.GetStorage(key)) != key {
					t.Errorf("lost %s", key)
				}
			}
		})
	}
	for range 8 {
		SetTunnelCacheSleeping(true)
		SetTunnelCacheSleeping(false)
	}
	workers.Wait()
	deadline := time.Now().Add(3 * time.Second)
	for {
		activeCache.gate.Lock()
		closed := activeCache.db == nil
		activeCache.gate.Unlock()
		if closed {
			break
		}
		if time.Now().After(deadline) {
			t.Fatal("idle cache retained a file lock")
		}
		time.Sleep(10 * time.Millisecond)
	}
	checkUnlocked(path)
}

func TestTunnelCachePrivateDirMigrationAndClearToken(t *testing.T) {
	root := t.TempDir()
	appGroup := filepath.Join(root, "AppGroup")
	home := filepath.Join(appGroup, "Working")
	privateDir := filepath.Join(root, "PrivateCache")
	if err := os.MkdirAll(home, 0700); err != nil {
		t.Fatal(err)
	}

	// Seed a legacy App Group cache.db before enabling privateDir.
	SetHomeDir(home)
	SetCacheDir("")
	defer SetCacheDir("")
	defer releaseTunnelCache()
	if err := prepareTunnelCache(home); err != nil {
		t.Fatal(err)
	}
	cachefile.Cache().SetStorage("migrated", []byte("yes"))
	releaseTunnelCache()
	_ = os.Remove(filepath.Join(appGroup, ".cache-gate"))
	_ = os.Remove(filepath.Join(appGroup, ".cache-owner.fifo"))

	// Switch to process-private cache directory: legacy cache.db migrates
	// once and App Group stays completely free of bbolt / lock files.
	SetCacheDir(privateDir)
	if err := prepareTunnelCache(home); err != nil {
		t.Fatalf("prepare private cache: %v", err)
	}
	if got := string(cachefile.Cache().GetStorage("migrated")); got != "yes" {
		t.Fatalf("migrated value = %q, want yes", got)
	}
	cachefile.Cache().SetStorage("fresh", []byte("ok"))

	for _, forbidden := range []string{
		filepath.Join(home, "cache.db"),
		filepath.Join(appGroup, ".cache-gate"),
		filepath.Join(appGroup, ".cache-owner.fifo"),
	} {
		if _, err := os.Stat(forbidden); !errors.Is(err, os.ErrNotExist) {
			t.Errorf("expected %s absent from App Group, stat err = %v", forbidden, err)
		}
	}
	if _, err := os.Stat(filepath.Join(privateDir, "cache.db")); err != nil {
		t.Fatalf("private cache.db missing: %v", err)
	}
	releaseTunnelCache()

	// Host Clear Cache writes .cache-clear-token in App Group Working/.
	tokenPath := filepath.Join(home, cacheClearTokenName)
	if err := os.WriteFile(tokenPath, []byte("token-1"), 0600); err != nil {
		t.Fatal(err)
	}
	if err := prepareTunnelCache(home); err != nil {
		t.Fatalf("prepare after clear token-1: %v", err)
	}
	if got := cachefile.Cache().GetStorage("fresh"); got != nil {
		t.Fatalf("stale key survived clear token-1: %q", got)
	}
	cachefile.Cache().SetStorage("after-clear", []byte("kept"))
	releaseTunnelCache()

	// Reopening with the same token keeps post-clear state.
	if err := prepareTunnelCache(home); err != nil {
		t.Fatalf("reopen same token: %v", err)
	}
	if got := string(cachefile.Cache().GetStorage("after-clear")); got != "kept" {
		t.Fatalf("post-clear value lost on same token: %q", got)
	}
	releaseTunnelCache()

	// A new token clears the private cache again.
	if err := os.WriteFile(tokenPath, []byte("token-2"), 0600); err != nil {
		t.Fatal(err)
	}
	if err := prepareTunnelCache(home); err != nil {
		t.Fatalf("prepare after clear token-2: %v", err)
	}
	if got := cachefile.Cache().GetStorage("after-clear"); got != nil {
		t.Fatalf("value survived clear token-2: %q", got)
	}
}
