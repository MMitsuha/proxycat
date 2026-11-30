package libmihomo

import (
	"runtime/debug"
	"testing"
	"time"

	"github.com/metacubex/mihomo/tunnel/statistic"
)

func TestNewOOMPolicyDefaultsAndThresholds(t *testing.T) {
	policy := newOOMPolicy(0, "ios")
	if policy.limit != 40<<20 {
		t.Fatalf("limit = %d MiB, want 40 MiB", policy.limit>>20)
	}
	if policy.safety != defaultMemorySafety {
		t.Fatalf("safety = %d, want %d", policy.safety, defaultMemorySafety)
	}
	if policy.triggerAt != 35<<20 {
		t.Fatalf("triggerAt = %d MiB, want 35 MiB", policy.triggerAt>>20)
	}
	if policy.warnAt != 30<<20 {
		t.Fatalf("warnAt = %d MiB, want 30 MiB", policy.warnAt>>20)
	}
}

func TestNewOOMPolicyCapsIOSBudget(t *testing.T) {
	const mib = 1 << 20
	for _, tt := range []struct {
		name, platform string
		estimate       int64
		want           uint64
	}{
		{"iOS estimate above cap", "ios", 50, 40},
		{"iOS estimate below cap", "ios", 38, 38},
		{"macOS budget", "darwin", 256, 256},
	} {
		t.Run(tt.name, func(t *testing.T) {
			if got := newOOMPolicy(tt.estimate*mib, tt.platform).limit; got != tt.want*mib {
				t.Fatalf("limit = %d MiB, want %d MiB", got/mib, tt.want)
			}
		})
	}
}

func TestNewOOMPolicyCapsSafetyForSmallBudgets(t *testing.T) {
	const limit = 8 * 1024 * 1024
	policy := newOOMPolicy(limit, "ios")
	if policy.safety != limit/4 {
		t.Fatalf("safety = %d, want %d", policy.safety, limit/4)
	}
	if got := policy.classify(oomPressureCritical, 3*1024*1024); got != oomPressureNormal {
		t.Fatalf("recovered small-budget tunnel remained in state %v", got)
	}
}

func TestGoLimitReservesProcessOverhead(t *testing.T) {
	const mib = 1 << 20
	policy := newOOMPolicy(50*mib, "darwin")
	for _, tt := range []struct {
		name                     string
		footprint, goUsage, want uint64
	}{
		{"native allocation", 22, 8, 26},
		{"Go accounting exceeds footprint", 7, 8, 40},
		{"unknown footprint", 0, 8, 40},
		{"no headroom for growth", 56, 10, 10},
		{"Go already exceeds warning", 61, 44, 40},
	} {
		t.Run(tt.name, func(t *testing.T) {
			if got := policy.goMemoryLimit(tt.footprint*mib, tt.goUsage*mib); got != int64(tt.want*mib) {
				t.Fatalf("Go memory limit = %d MiB, want %d MiB", got/mib, tt.want)
			}
		})
	}
}

type oomTestConnection struct {
	statistic.Tracker
}

func (*oomTestConnection) ID() string { return "oom-test-connection" }
func (c *oomTestConnection) Close() error {
	statistic.DefaultManager.Leave(c)
	return nil
}

func TestWatchdogChecksFootprintBeforeDroppingConnections(t *testing.T) {
	for _, tc := range []struct {
		name          string
		budget        int64
		wantPressure  oomPressure
		wantConnected bool
	}{
		{"reclaimed spike", 1 << 40, oomPressureNormal, true},
		{"sustained pressure", 1024, oomPressureCritical, false},
	} {
		t.Run(tc.name, func(t *testing.T) {
			policy := newOOMPolicy(tc.budget, "darwin")
			w := newOOMWatchdog(policy)
			defer w.cancel()
			conn := &oomTestConnection{}
			statistic.DefaultManager.Join(conn)
			defer statistic.DefaultManager.Leave(conn)

			got := w.evaluate(policy, policy.triggerAt)
			connected := statistic.DefaultManager.Get(conn.ID()) != nil
			if got != tc.wantPressure || connected != tc.wantConnected {
				t.Fatalf("after reclaim: pressure=%v connected=%t, want %v %t", got, connected, tc.wantPressure, tc.wantConnected)
			}
		})
	}
}

func TestMemoryPressureNotificationCoalesces(t *testing.T) {
	w := newOOMWatchdog(newOOMPolicy(0, "ios"))
	defer w.cancel()
	if !killer.CompareAndSwap(nil, w) {
		t.Fatal("watchdog already running")
	}
	defer killer.Store(nil)

	NotifyMemoryPressure()
	NotifyMemoryPressure()
	select {
	case <-w.wake:
	default:
		t.Fatal("missing wake after pressure notification")
	}
	select {
	case <-w.wake:
		t.Fatal("pending pressure notifications should coalesce")
	default:
	}
}

func TestWatchdogRestoresPreviousRuntimeSettings(t *testing.T) {
	const previousLimit = 128 << 20
	defer debug.SetMemoryLimit(debug.SetMemoryLimit(previousLimit))
	defer debug.SetGCPercent(debug.SetGCPercent(75))
	startOOMKiller()
	defer stopOOMKiller()
	if got := debug.SetMemoryLimit(-1); got > 30<<20 || got <= 0 {
		t.Fatalf("running Go limit = %d, want within the default warning budget", got)
	}
	stopOOMKiller()
	if got := debug.SetMemoryLimit(-1); got != previousLimit {
		t.Fatalf("after stop: Go limit = %d, want %d", got, previousLimit)
	}
	if got := debug.SetGCPercent(75); got != 75 {
		t.Fatalf("after stop: GC percent = %d, want 75", got)
	}
}

func TestOOMPolicyClassifyAndHysteresis(t *testing.T) {
	policy := newOOMPolicy(40<<20, "ios")

	if got := policy.classify(oomPressureNormal, policy.warnAt-1); got != oomPressureNormal {
		t.Fatalf("below warn = %v, want normal", got)
	}
	if got := policy.classify(oomPressureNormal, policy.warnAt); got != oomPressureWarning {
		t.Fatalf("at warn = %v, want warning", got)
	}
	if got := policy.classify(oomPressureWarning, policy.triggerAt); got != oomPressureCritical {
		t.Fatalf("at trigger = %v, want critical", got)
	}
	if got := policy.classify(oomPressureCritical, policy.warnAt); got != oomPressureCritical {
		t.Fatalf("at warning while critical = %v, want critical", got)
	}
	if got := policy.classify(oomPressureCritical, policy.warnAt-1); got != oomPressureNormal {
		t.Fatalf("below warning while critical = %v, want normal", got)
	}
}

func TestWatchdogRearmsAtRecoveredWorkingSet(t *testing.T) {
	const mib = 1 << 20
	policy := newOOMPolicy(40*mib, "ios")
	state := oomPressureNormal
	episodes := 0
	for _, usage := range []uint64{38 * mib, 33 * mib, 25 * mib, 38 * mib} {
		next := policy.classify(state, usage)
		if next == oomPressureCritical && state != oomPressureCritical {
			episodes++
		}
		state = next
	}
	if episodes != 2 {
		t.Fatalf("observed %d critical episodes, want 2", episodes)
	}
}

func TestNextOOMInterval(t *testing.T) {
	if got := nextOOMInterval(oomSlowPoll, oomPressureCritical); got != oomFastPoll {
		t.Fatalf("critical interval = %v, want %v", got, oomFastPoll)
	}
	if got := nextOOMInterval(oomFastPoll, oomPressureWarning); got != oomWarnPoll {
		t.Fatalf("warning interval = %v, want %v", got, oomWarnPoll)
	}
	if got := nextOOMInterval(50*time.Millisecond, oomPressureNormal); got != 2*oomFastPoll {
		t.Fatalf("normal first interval = %v, want %v", got, 2*oomFastPoll)
	}
	if got := nextOOMInterval(8*time.Second, oomPressureNormal); got != oomSlowPoll {
		t.Fatalf("normal capped interval = %v, want %v", got, oomSlowPoll)
	}
}
