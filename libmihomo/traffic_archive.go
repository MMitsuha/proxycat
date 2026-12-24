package libmihomo

import (
	"crypto/rand"
	"encoding/json"
	"errors"
	"io"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"syscall"
	"time"

	"github.com/metacubex/mihomo/tunnel/statistic"
)

// The host is the sole owner of policy. Matching both generations prevents
// an extension flush queued before reset or opt-out from undoing the action.
type trafficPolicy struct {
	Generation string `json:"generation"`
	Consent    string `json:"consent"`
}

func readTrafficJSON(path string, value any) error {
	f, err := os.Open(path)
	if err != nil {
		return err
	}
	defer f.Close()
	return json.NewDecoder(io.LimitReader(f, 1<<20)).Decode(value)
}

func readTrafficPolicy(dir string) (trafficPolicy, error) {
	var policy trafficPolicy
	err := readTrafficJSON(filepath.Join(dir, "policy.json"), &policy)
	if errors.Is(err, os.ErrNotExist) {
		return trafficPolicy{}, nil
	}
	return policy, err
}

// Serialize only the short publication/clear operation. Never block the
// tunnel waiting for a suspended host to release a lock.
func writeTrafficArchive(dir string, operation func() error) error {
	lock, err := os.OpenFile(filepath.Join(dir, ".lock"), os.O_CREATE|os.O_RDWR|syscall.O_NOFOLLOW, 0600)
	if err != nil {
		return err
	}
	defer lock.Close()
	if err := syscall.Flock(int(lock.Fd()), syscall.LOCK_EX|syscall.LOCK_NB); err != nil {
		return err
	}
	return operation()
}

func writeTrafficJSON(dir, name string, value any) error {
	tmp := filepath.Join(dir, ".pending")
	f, err := os.OpenFile(tmp, os.O_CREATE|os.O_TRUNC|os.O_WRONLY|syscall.O_NOFOLLOW, 0600)
	if err != nil {
		return err
	}
	defer os.Remove(tmp)
	err = json.NewEncoder(f).Encode(value)
	closeErr := f.Close()
	if err != nil {
		return err
	}
	if closeErr != nil {
		return closeErr
	}
	return os.Rename(tmp, filepath.Join(dir, name))
}

func (d *trafficDay) applyPolicy(policy trafficPolicy) {
	if policy.Consent == "" || d.Consent != policy.Consent {
		delete(d.Breakdown, "domain")
	}
	d.trafficPolicy = policy
}

func (d trafficDay) save(dir string) error {
	return writeTrafficArchive(dir, func() error {
		p, err := readTrafficPolicy(dir)
		if err != nil || p.Generation != d.Generation {
			return err
		}
		d.applyPolicy(p)
		return writeTrafficJSON(dir, d.Day+".json", d)
	})
}

// ConfigureTrafficAnalysis is invoked by the host, also while the VPN is off.
// Disabling clears just domain rows and rotates consent even if re-enabled
// before the next poll. Reset leaves the current preference intact.
func ConfigureTrafficAnalysis(dir string, domains, reset bool) error {
	return writeTrafficArchive(dir, func() error {
		p, err := readTrafficPolicy(dir)
		if err != nil && !reset {
			return err
		}
		if reset {
			p.Generation = rand.Text()
		}
		if !domains {
			p.Consent = ""
		} else if p.Consent == "" {
			p.Consent = rand.Text()
		}
		if err := writeTrafficJSON(dir, "policy.json", p); err != nil {
			return err
		}
		if !reset && domains {
			return nil
		}
		return visitTrafficDays(dir, func(path, day string) error {
			if reset {
				return os.Remove(path)
			}
			var d trafficDay
			if err := readTrafficJSON(path, &d); err != nil || d.Generation != p.Generation {
				// An unreadable file cannot be reliably redacted.
				return os.Remove(path)
			}
			if d.Consent == "" && len(d.Breakdown["domain"]) == 0 {
				return nil
			}
			d.applyPolicy(p)
			return writeTrafficJSON(dir, day+".json", d)
		})
	})
}

func visitTrafficDays(dir string, visit func(path, day string) error) error {
	files, err := os.ReadDir(dir)
	if err != nil {
		return err
	}
	var result error
	for _, file := range files {
		day, ok := strings.CutSuffix(file.Name(), ".json")
		if !ok || !file.Type().IsRegular() {
			continue
		}
		if _, err := time.Parse(time.DateOnly, day); err != nil {
			continue
		}
		if err := visit(filepath.Join(dir, file.Name()), day); err != nil {
			result = err
		}
	}
	return result
}

type trafficCollector struct {
	trafficSampler
	dir       string
	lastFlush time.Time
	dirty     bool
}

func (c *trafficCollector) sample(manager *statistic.Manager, now time.Time, force bool) {
	if manager == nil {
		return
	}
	up, down := manager.Total()
	total := trafficBytes{up, down}
	today := now.Format(time.DateOnly)
	p, err := readTrafficPolicy(c.dir)
	if err != nil {
		return
	}
	if c.day.Generation != p.Generation {
		c.trafficSampler = trafficSampler{}
		c.dirty = false
	}
	// Compare with the previous sample before a midnight rollover replaces
	// the day record. Do not charge a partial pre-consent interval to a host.
	c.skipDomains = c.day.Consent != p.Consent
	if c.day.Day != today {
		if c.dirty && c.day.save(c.dir) != nil {
			return
		}
		var day trafficDay
		if err := readTrafficJSON(filepath.Join(c.dir, today+".json"), &day); err != nil || day.Generation != p.Generation || day.Day != today {
			day = trafficDay{Day: today}
		}
		day.applyPolicy(p)
		c.day, c.dirty = day, false
		c.lastFlush = time.Time{}
		cutoff := now.AddDate(0, 0, -29).Format(time.DateOnly)
		_ = writeTrafficArchive(c.dir, func() error {
			return visitTrafficDays(c.dir, func(path, key string) error {
				if key < cutoff || key > today {
					return os.Remove(path)
				}
				return nil
			})
		})
	}
	if c.skipDomains {
		c.day.applyPolicy(p)
	}
	if c.last.IsZero() || c.total != total || c.skipDomains {
		if !c.last.IsZero() && c.total != total {
			c.dirty = true
		}
		c.record(now, total, trafficProfileID.Load(), trafficNetwork.Load(), func(visit func(*statistic.TrackerInfo) bool) {
			manager.Range(func(t statistic.Tracker) bool { return visit(t.Info()) })
		})
	}
	// Wake for neither an idle tracker scan nor an idle write. Publish the
	// first populated interval promptly, then coalesce for flash and power.
	if c.dirty && (force || now.Sub(c.lastFlush) >= 30*time.Second) && c.day.save(c.dir) == nil {
		c.dirty = false
		c.lastFlush = now
	}
}

var trafficSession struct {
	sync.Mutex
	stop, done chan struct{}
}

// StartTrafficAnalysis runs only in the network extension with a private,
// backup-excluded directory supplied by the platform.
func StartTrafficAnalysis(dir string) {
	trafficSession.Lock()
	defer trafficSession.Unlock()
	if dir == "" || trafficSession.stop != nil {
		return
	}
	stop, done := make(chan struct{}), make(chan struct{})
	trafficSession.stop, trafficSession.done = stop, done
	go func() {
		defer close(done)
		ticker := time.NewTicker(5 * time.Second)
		defer ticker.Stop()
		c := trafficCollector{dir: dir}
		c.sample(statistic.DefaultManager, logTimeNow(), false)
		for {
			select {
			case <-ticker.C:
				c.sample(statistic.DefaultManager, logTimeNow(), false)
			case <-stop:
				c.sample(statistic.DefaultManager, logTimeNow(), true)
				return
			}
		}
	}()
}

// StopTrafficAnalysis publishes any final deltas before the tunnel shuts down.
func StopTrafficAnalysis() {
	trafficSession.Lock()
	defer trafficSession.Unlock()
	if trafficSession.stop == nil {
		return
	}
	close(trafficSession.stop)
	<-trafficSession.done
	trafficSession.stop, trafficSession.done = nil, nil
}
