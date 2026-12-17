package libmihomo

import (
	"runtime"

	C "github.com/metacubex/mihomo/constant"
	"github.com/metacubex/mihomo/log"
	"github.com/metacubex/mihomo/tunnel/statistic"
)

// Traffic is a snapshot of cumulative + instantaneous transfer.
// Flat fields only — required for gomobile.
type Traffic struct {
	Up            int64 // bytes/sec, current second
	Down          int64
	UploadTotal   int64
	DownloadTotal int64
	Connections   int64
}

// TrafficNow returns the current traffic snapshot.
func TrafficNow() *Traffic {
	mgr := statistic.DefaultManager
	if mgr == nil {
		return &Traffic{}
	}
	up, down := mgr.Now()
	upTotal, downTotal := mgr.Total()

	conns := int64(0)
	mgr.Range(func(_ statistic.Tracker) bool {
		conns++
		return true
	})
	if runtime.GOOS == "darwin" && conns >= 1024 {
		if w := killer.Load(); w != nil {
			w.connectionReport.Do(func() { reportConnections(mgr) })
		}
	}

	return &Traffic{
		Up:            up,
		Down:          down,
		UploadTotal:   upTotal,
		DownloadTotal: downTotal,
		Connections:   conns,
	}
}

// Report aggregates once per busy session without recording endpoints.
func reportConnections(mgr *statistic.Manager) {
	var total, tun, inner, udp, noDownload int
	mgr.Range(func(t statistic.Tracker) bool {
		total++
		info := t.Info()
		if info.DownloadTotal.Load() == 0 {
			noDownload++
		}
		if m := info.Metadata; m != nil {
			switch m.Type {
			case C.TUN:
				tun++
			case C.INNER:
				inner++
			}
			if m.NetWork == C.UDP {
				udp++
			}
		}
		return true
	})
	log.Warnln("[connections] active=%d tun=%d inner=%d udp=%d no_download=%d footprint=%d bytes", total, tun, inner, udp, noDownload, MemoryUsage())
}

// CloseAllConnections drops every active connection and returns how many
// trackers were closed.
func CloseAllConnections() int {
	mgr := statistic.DefaultManager
	if mgr == nil {
		return 0
	}
	count := 0
	mgr.Range(func(t statistic.Tracker) bool {
		_ = t.Close()
		count++
		return true
	})
	return count
}
