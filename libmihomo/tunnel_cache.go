package libmihomo

import (
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"runtime"
	"sync"
	"syscall"
	"time"

	"github.com/metacubex/bbolt"
	"github.com/metacubex/mihomo/component/profile/cachefile"
	"github.com/metacubex/mihomo/log"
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
	path := filepath.Join(home, "cache.db")
	if activeCache != nil {
		if activeCache.path != path {
			return errors.New("unexpected cache path")
		}
		return nil
	}
	owner, err := claimCache(filepath.Dir(home))
	if err != nil {
		return fmt.Errorf("claim tunnel cache: %w", err)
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
		c.timer = time.AfterFunc(time.Second, func() {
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
