package libmihomo

import (
	"bytes"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"sync"
	"syscall"
	"time"

	"github.com/metacubex/bbolt"
	"github.com/metacubex/mihomo/component/profile/cachefile"
	"github.com/metacubex/mihomo/log"
)

const (
	cacheClearTokenName = ".cache-clear-token"
	cacheIdleCloseDelay = 250 * time.Millisecond
)

// startMu protects the current session. A FIFO excludes other tunnel
// processes for the entire session, even across a Clear Cache unlink.
// bbolt itself exclusively locks the database for every open handle.
var activeCache *tunnelCache

func init() {
	if runtime.GOOS == "ios" {
		// Never let host validation or a late callback open a permanent DB.
		cachefile.SetCache(&cachefile.CacheFile{})
	}
}

func prepareTunnelCache(home string) error {
	dir := strings.TrimSpace(cacheDir.Load())
	ownerDir := filepath.Dir(home)
	privateDir := dir != "" && filepath.Clean(dir) != filepath.Clean(home)
	if !privateDir {
		dir = home
	} else {
		ownerDir = dir
		if err := os.MkdirAll(dir, 0700); err != nil {
			return fmt.Errorf("create tunnel cache dir: %w", err)
		}
	}
	path := filepath.Join(dir, "cache.db")
	if activeCache != nil {
		if activeCache.path != path {
			return errors.New("unexpected cache path")
		}
		return nil
	}
	owner, err := claimCache(ownerDir)
	if err != nil {
		return fmt.Errorf("claim tunnel cache: %w", err)
	}
	if privateDir {
		syncPrivateCache(home, dir, path)
	}
	cache := &tunnelCache{path: path, owner: owner}
	cache.gate.Lock()
	defer cache.gate.Unlock()
	// Check writability before installing any providers. Match mihomo's
	// recovery policy for corrupt files, never replacing a busy database.
	err = cache.open()
	if errors.Is(err, bbolt.ErrInvalid) || errors.Is(err, bbolt.ErrChecksum) || errors.Is(err, bbolt.ErrVersionMismatch) {
		if err = os.Remove(path); err == nil {
			err = cache.open()
		}
	}
	if err != nil {
		owner.Close()
		return fmt.Errorf("open tunnel cache: %w", err)
	}
	activeCache = cache
	cachefile.SetCache(&cachefile.CacheFile{DB: cache})
	return nil
}

// syncPrivateCache honors host-initiated Clear Cache tokens written in the
// App Group working directory and performs a one-time migration of any
// legacy <home>/cache.db into the extension's private container.
func syncPrivateCache(home, dir, privateDB string) {
	legacyDB := filepath.Join(home, "cache.db")
	hostToken, hostErr := os.ReadFile(filepath.Join(home, cacheClearTokenName))
	appliedTokenPath := filepath.Join(dir, cacheClearTokenName)
	if hostErr == nil {
		if trimmed := bytes.TrimSpace(hostToken); len(trimmed) > 0 {
			appliedToken, _ := os.ReadFile(appliedTokenPath)
			if !bytes.Equal(trimmed, bytes.TrimSpace(appliedToken)) {
				_ = os.Remove(privateDB)
				_ = os.Remove(legacyDB)
				_ = writeBytesAtomic(appliedTokenPath, trimmed, 0600)
				return
			}
		}
	}
	if _, err := os.Stat(privateDB); errors.Is(err, os.ErrNotExist) {
		if data, err := os.ReadFile(legacyDB); err == nil && len(data) > 0 {
			if err := writeBytesAtomic(privateDB, data, 0600); err == nil {
				_ = os.Remove(legacyDB)
			}
		}
	} else if err == nil {
		// Private DB already exists; clean up any stale App Group copy.
		_ = os.Remove(legacyDB)
	}
}

func writeBytesAtomic(path string, data []byte, perm os.FileMode) error {
	dir := filepath.Dir(path)
	tmp, err := os.CreateTemp(dir, ".tmp-*")
	if err != nil {
		return err
	}
	tmpPath := tmp.Name()
	defer os.Remove(tmpPath)
	if err := tmp.Chmod(perm); err != nil {
		_ = tmp.Close()
		return err
	}
	if _, err := tmp.Write(data); err != nil {
		_ = tmp.Close()
		return err
	}
	if err := tmp.Close(); err != nil {
		return err
	}
	return os.Rename(tmpPath, path)
}

func releaseTunnelCache() {
	if activeCache == nil {
		return
	}
	cachefile.SetCache(&cachefile.CacheFile{})
	if err := activeCache.Close(); err != nil {
		log.Warnln("[cache] close: %v", err)
	}
	activeCache = nil
}

// SetTunnelCacheSleeping drains transactions before iOS suspends the
// extension. DNS and script requests during sleep can still use storage.
func SetTunnelCacheSleeping(sleeping bool) {
	startMu.Lock()
	defer startMu.Unlock()
	if activeCache != nil {
		activeCache.setSleeping(sleeping)
	}
}

// Expose transactions only, so neither a fake-IP pool nor a script worker
// can retain a raw database pointer across sleep or a session handoff.
type tunnelCache struct {
	path     string
	owner    *os.File
	gate     sync.RWMutex // writers drain all in-flight transactions
	openMu   sync.Mutex   // serialize lazy open among concurrent readers
	db       *bbolt.DB
	timer    *time.Timer
	sleeping bool
}

func (c *tunnelCache) Path() string { return c.path }

// Called with gate held. Limit how long a handle stays
// open even when iOS does not send a sleep callback (0xdead10cc).
func (c *tunnelCache) open() error {
	c.openMu.Lock()
	defer c.openMu.Unlock()
	if c.db != nil {
		return nil
	}
	db, err := bbolt.Open(c.path, 0600, &bbolt.Options{Timeout: time.Second, NoStatistics: true})
	if err != nil {
		return err
	}
	c.db = db
	if !c.sleeping {
		c.timer = time.AfterFunc(cacheIdleCloseDelay, func() {
			c.gate.Lock()
			defer c.gate.Unlock()
			if c.db == db {
				c.closeHandle()
			}
		})
	}
	return nil
}

func (c *tunnelCache) closeHandle() {
	if c.timer != nil {
		c.timer.Stop()
		c.timer = nil
	}
	if c.db != nil {
		if err := c.db.Close(); err != nil {
			log.Warnln("[cache] close database: %v", err)
		}
		c.db = nil
	}
}

func (c *tunnelCache) setSleeping(sleeping bool) {
	c.gate.Lock()
	defer c.gate.Unlock()
	// A transaction started during sleep can still be releasing its
	// handle when wake arrives. That handle has no expiry timer.
	if sleeping || c.sleeping {
		c.closeHandle()
	}
	c.sleeping = sleeping
}

func (c *tunnelCache) Close() error {
	c.gate.Lock()
	defer c.gate.Unlock()
	if c.owner == nil {
		return nil
	}
	c.closeHandle()
	err := c.owner.Close()
	c.owner = nil
	return err
}

func (c *tunnelCache) transact(run func(*bbolt.DB, func(*bbolt.Tx) error) error, fn func(*bbolt.Tx) error) error {
	c.gate.RLock()
	defer func() {
		sleeping := c.sleeping
		c.gate.RUnlock()
		if sleeping {
			c.gate.Lock()
			if c.sleeping {
				c.closeHandle()
			}
			c.gate.Unlock()
		}
	}()
	if c.owner == nil {
		return bbolt.ErrDatabaseNotOpen
	}
	if err := c.open(); err != nil {
		return err
	}
	return run(c.db, fn)
}

func (c *tunnelCache) View(fn func(*bbolt.Tx) error) error { return c.transact((*bbolt.DB).View, fn) }
func (c *tunnelCache) Update(fn func(*bbolt.Tx) error) error {
	return c.transact((*bbolt.DB).Update, fn)
}
func (c *tunnelCache) Batch(fn func(*bbolt.Tx) error) error { return c.transact((*bbolt.DB).Batch, fn) }

// claimCache mirrors the widget's liveness check, but serializes the
// check and claim so two starting providers cannot both become writers.
// A FIFO has no socket path length limit and needs no crash cleanup.
func claimCache(dir string) (*os.File, error) {
	gate, err := os.OpenFile(filepath.Join(dir, ".cache-gate"), os.O_CREATE|os.O_RDWR|syscall.O_NOFOLLOW, 0600)
	if err != nil {
		return nil, err
	}
	defer gate.Close()
	if err := syscall.Flock(int(gate.Fd()), syscall.LOCK_EX|syscall.LOCK_NB); err != nil {
		return nil, err
	}

	path := filepath.Join(dir, ".cache-owner.fifo")
	if err := syscall.Mkfifo(path, 0600); err != nil && !errors.Is(err, syscall.EEXIST) {
		return nil, err
	}
	const flags = syscall.O_NONBLOCK | syscall.O_NOFOLLOW
	probe, err := os.OpenFile(path, os.O_WRONLY|flags, 0)
	if err == nil {
		probe.Close()
		return nil, syscall.EBUSY
	}
	// ENXIO means no process holds the read end. Fail closed on other errors.
	if !errors.Is(err, syscall.ENXIO) {
		return nil, err
	}
	return os.OpenFile(path, os.O_RDONLY|flags, 0)
}
