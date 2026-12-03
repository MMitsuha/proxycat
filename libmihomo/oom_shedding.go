package libmihomo

import (
	"runtime/debug"
	"time"

	"github.com/metacubex/mihomo/common/memorypressure"
	"github.com/metacubex/mihomo/log"
	"github.com/metacubex/mihomo/tunnel/statistic"
	smemory "github.com/metacubex/sing/common/memory"
)

const (
	growthSampleInterval   = time.Second
	idleObservationWindow  = 5 * time.Second
	minimumFootprintGrowth = 256 << 10
	reclaimCooldown        = 5 * time.Second
	sheddingCooldown       = 30 * time.Second
	maxSampledConnections  = 32
	maxShedConnections     = 2
)

type oomReading struct {
	footprint uint64
	headroom  int64 // os_proc_available_memory, or -1 if unavailable
}

func reclaimIOSMemory() oomReading {
	debug.FreeOSMemory()
	return oomReading{smemory.Total(), readSystemHeadroom()}
}

func (p oomPolicy) classifyIOS(previous oomPressure, sample oomReading) oomPressure {
	if sample.footprint == 0 && sample.headroom < 0 {
		return previous
	}
	usage := sample.footprint
	if sample.headroom >= 0 {
		usage = max(usage, saturatingSub(p.limit, uint64(sample.headroom)))
	}
	// Ease restrictions once there is a margin of up to 1 MiB at either boundary.
	margin := p.safety / 5
	switch {
	case usage >= p.triggerAt || previous == oomPressureCritical && usage >= p.triggerAt-margin:
		return oomPressureCritical
	case usage >= p.warnAt || previous >= oomPressureWarning && usage >= p.warnAt-margin:
		return oomPressureWarning
	default:
		return oomPressureNormal
	}
}

type iosPressureResponse struct {
	lastReclaim, lastShed      time.Time
	reclaimed, shedThisEpisode bool
	growth                     footprintGrowth
}

func (w *oomWatchdog) setIOSLevel(next oomPressure, p oomPolicy, reading oomReading) {
	previous := oomPressure(w.state.Swap(uint32(next)))
	if next != previous {
		memorypressure.SetLevel(int(next))
		log.Infoln("[OOM] level %d -> %d: footprint=%d headroom=%d budget=%d bytes", previous, next, reading.footprint, reading.headroom, p.limit)
	}
}

func (w *oomWatchdog) evaluateIOS(p oomPolicy, now time.Time, sample oomReading, reclaim func() oomReading) oomPressure {
	previous := oomPressure(w.state.Load())
	next := p.classifyIOS(previous, sample)
	w.setIOSLevel(next, p, sample) // apply admission pacing before forcing GC
	response := &w.ios
	if previous != oomPressureCritical {
		response.reclaimed = false
	}
	if previous == oomPressureNormal {
		response.shedThisEpisode = false
	}
	if next == oomPressureCritical && !response.reclaimed && now.Sub(response.lastReclaim) >= reclaimCooldown {
		before := sample
		sample = reclaim()
		response.lastReclaim = now
		response.reclaimed = true
		logIOSReclaim("GC", p, before, sample, 0)
		next = p.classifyIOS(oomPressureCritical, sample)
		w.setIOSLevel(next, p, sample)
	}

	// A capped policy budget is a reason to pace work. Destructive action
	// additionally requires evidence of an exhausted device allowance.
	if !response.reclaimed || next != oomPressureCritical || sample.headroom < 0 || uint64(sample.headroom) > p.safety/2 || sample.footprint == 0 {
		response.growth = footprintGrowth{}
		return next
	}
	if response.shedThisEpisode || now.Sub(response.lastShed) < sheddingCooldown {
		return next
	}
	if attempts := response.growth.observe(now, sample.footprint); attempts > 0 {
		response.shedThisEpisode = true
		response.lastShed = now
		response.lastReclaim = now
		before := sample
		sample = reclaim()
		logIOSReclaim("idle connections", p, before, sample, attempts)
		next = p.classifyIOS(oomPressureCritical, sample)
		w.setIOSLevel(next, p, sample)
		response.growth = footprintGrowth{}
	}
	return next
}

func logIOSReclaim(action string, p oomPolicy, before, after oomReading, attempts int) {
	log.Warnln("[OOM] %s: close_attempts=%d footprint=%d->%d headroom=%d->%d budget=%d bytes", action, attempts, before.footprint, after.footprint, before.headroom, after.headroom, p.limit)
}

type footprintGrowth struct {
	previousAt         time.Time
	previous, baseline uint64
	increases          int
	connections        connectionActivitySample
}

func (g *footprintGrowth) observe(now time.Time, footprint uint64) int {
	if now.Sub(g.previousAt) < growthSampleInterval {
		return 0
	}
	if g.previous == 0 || footprint <= g.previous {
		g.baseline = footprint
		g.increases = 0
	} else {
		g.increases++
	}
	g.previous = footprint
	g.previousAt = now
	if now.Sub(g.connections.at) < idleObservationWindow {
		return 0
	}

	if !g.connections.at.IsZero() && g.increases >= 2 && footprint-g.baseline >= minimumFootprintGrowth {
		if count := g.connections.closeIdle(statistic.DefaultManager); count > 0 {
			return count
		}
	}
	g.connections.sample(statistic.DefaultManager, now)
	return 0
}

// Retain only IDs and cumulative counters. Holding trackers would keep
// connections and their buffers alive after a natural disconnect.
type connectionActivitySample struct {
	at      time.Time
	count   int
	entries [maxSampledConnections]struct {
		id       string
		up, down int64
	}
}

func (s *connectionActivitySample) sample(mgr *statistic.Manager, now time.Time) {
	*s = connectionActivitySample{at: now}
	if mgr == nil {
		return
	}
	mgr.Range(func(c statistic.Tracker) bool {
		entry := &s.entries[s.count]
		info := c.Info()
		entry.id = c.ID()
		entry.up = info.UploadTotal.Load()
		entry.down = info.DownloadTotal.Load()
		s.count++
		return s.count < len(s.entries)
	})
}

func (s *connectionActivitySample) closeIdle(mgr *statistic.Manager) int {
	if mgr == nil {
		return 0
	}
	live := 0
	entries := s.entries[:s.count]
	for _, entry := range entries {
		if mgr.Get(entry.id) != nil {
			live++
		}
	}
	// Keep at least half the observed live connections. Count attempts even if
	// the underlying socket returns an error: Close can already have untracked it.
	limit := min(maxShedConnections, live/2)
	attempts := 0
	for _, entry := range entries {
		if attempts == limit {
			break
		}
		conn := mgr.Get(entry.id)
		if conn == nil {
			continue
		}
		info := conn.Info()
		if info.UploadTotal.Load() == entry.up && info.DownloadTotal.Load() == entry.down {
			_ = conn.Close()
			attempts++
		}
	}
	return attempts
}
