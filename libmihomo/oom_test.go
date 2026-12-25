package libmihomo

import (
	"errors"
	"runtime/debug"
	"testing"
	"time"

	"github.com/metacubex/mihomo/common/memorypressure"
	"github.com/metacubex/mihomo/common/utils"
	"github.com/metacubex/mihomo/tunnel/statistic"
)

func TestNewOOMPolicyDefaultsAndThresholds(t *testing.T) {
	policy := newOOMPolicy(0, "ios")
	if policy.limit != 45<<20 {
		t.Fatalf("limit = %d MiB, want 45 MiB", policy.limit>>20)
	}
	if policy.safety != defaultMemorySafety {
		t.Fatalf("safety = %d, want %d", policy.safety, defaultMemorySafety)
	}
	if policy.triggerAt != 40<<20 {
		t.Fatalf("triggerAt = %d MiB, want 40 MiB", policy.triggerAt>>20)
	}
	if policy.warnAt != 35<<20 {
		t.Fatalf("warnAt = %d MiB, want 35 MiB", policy.warnAt>>20)
	}
}

func TestNewOOMPolicyCapsIOSBudget(t *testing.T) {
	const mib = 1 << 20
	for _, tt := range []struct {
		name, platform string
		estimate       int64
		want           uint64
	}{
		{"iOS estimate above cap", "ios", 50, 45},
		{"iOS estimate below cap", "ios", 43, 43},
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
	if got := debug.SetMemoryLimit(-1); got > 35<<20 || got <= 0 {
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

func TestDesktopOOMPolicyClassifyAndHysteresis(t *testing.T) {
	policy := newOOMPolicy(40<<20, "darwin")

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

func TestDesktopWatchdogRearmsAtRecoveredWorkingSet(t *testing.T) {
	const mib = 1 << 20
	policy := newOOMPolicy(40*mib, "darwin")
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

func TestNextOOMIntervalAfterReset(t *testing.T) {
	if got := nextOOMIntervalAfter(oomSlowPoll, oomPressureNormal, true); got != oomFastPoll {
		t.Fatalf("reset normal interval = %v, want %v", got, oomFastPoll)
	}
	if got := nextOOMIntervalAfter(oomSlowPoll, oomPressureNormal, false); got != oomSlowPoll {
		t.Fatalf("non-reset normal interval = %v, want %v", got, oomSlowPoll)
	}
	if got := nextOOMIntervalAfter(oomSlowPoll, oomPressureWarning, true); got != oomWarnPoll {
		t.Fatalf("reset warning interval = %v, want %v", got, oomWarnPoll)
	}
	if got := nextOOMIntervalAfter(oomSlowPoll, oomPressureCritical, true); got != oomFastPoll {
		t.Fatalf("reset critical interval = %v, want %v", got, oomFastPoll)
	}
}

func TestResetOOMPollWakesWatchdogAndConsumesFlag(t *testing.T) {
	w := newOOMWatchdog(newOOMPolicy(1<<40, "darwin"))
	if !killer.CompareAndSwap(nil, w) {
		t.Fatal("watchdog already running")
	}
	defer killer.Store(nil)

	go w.run()
	defer w.stop()

	resetOOMPoll()
	deadline := time.Now().Add(time.Second)
	for w.resetPoll.Load() && time.Now().Before(deadline) {
		time.Sleep(time.Millisecond)
	}
	if w.resetPoll.Load() {
		t.Fatal("watchdog run loop did not consume resetPoll flag after resetOOMPoll")
	}
}

type monitoredTestConnection struct {
	statistic.Tracker
	info    statistic.TrackerInfo
	onClose func() error
}

func (c *monitoredTestConnection) ID() string                   { return c.info.UUID.String() }
func (c *monitoredTestConnection) Info() *statistic.TrackerInfo { return &c.info }
func (c *monitoredTestConnection) Close() error {
	statistic.DefaultManager.Leave(c)
	if c.onClose != nil {
		return c.onClose()
	}
	return nil
}

func joinMonitoredTestConnection(t *testing.T) *monitoredTestConnection {
	c := &monitoredTestConnection{}
	c.info.UUID = utils.NewUUIDV4()
	c.info.Start = time.Now().Add(-time.Hour)
	statistic.DefaultManager.Join(c)
	t.Cleanup(func() { statistic.DefaultManager.Leave(c) })
	return c
}

func TestIOSCriticalNeverDropsAllConnections(t *testing.T) {
	t.Cleanup(memorypressure.Reset)
	p := newOOMPolicy(1024, "ios")
	w := newOOMWatchdog(p)
	defer w.cancel()
	conn := joinMonitoredTestConnection(t)
	w.evaluate(p, 2048)
	if statistic.DefaultManager.Get(conn.ID()) == nil {
		t.Fatal("first critical sample closed the active connection")
	}
}

func TestIOSWatchdogSheddingRequiresRealHeadroomGrowthAndIdleEvidence(t *testing.T) {
	const mib = 1 << 20
	for _, tc := range []struct {
		name       string
		headroom   int64
		growth     uint64
		wantClosed int
	}{
		{"unknown allowance", -1, mib, 0},
		{"ample allowance", 20 * mib, mib, 0},
		{"stable footprint", 0, 0, 0},
		{"rising footprint and exhausted allowance", 0, mib, 2},
	} {
		t.Run(tc.name, func(t *testing.T) {
			p := newOOMPolicy(40*mib, "ios")
			w := newOOMWatchdog(p)
			defer w.cancel()
			t.Cleanup(memorypressure.Reset)
			var conns []*monitoredTestConnection
			for range 8 {
				conns = append(conns, joinMonitoredTestConnection(t))
			}
			start := time.Now()
			reclaims := 0
			for i := 0; i < 45; i++ {
				conns[0].info.UploadTotal.Add(10)
				conns[1].info.DownloadTotal.Add(10)
				reading := oomReading{footprint: 36*mib + uint64(i)*tc.growth, headroom: tc.headroom}
				reclaim := func() oomReading { reclaims++; return reading }
				w.evaluateIOS(p, start.Add(time.Duration(i)*time.Second), reading, reclaim)
				if i < 2 {
					for _, c := range conns {
						if statistic.DefaultManager.Get(c.ID()) == nil {
							t.Fatalf("tracker dropped on early observation %d", i)
						}
					}
				}
			}
			closed := 0
			for i, c := range conns {
				if statistic.DefaultManager.Get(c.ID()) == nil {
					closed++
					if i < 2 {
						t.Fatal("connection with ongoing traffic was shed")
					}
				}
			}
			if closed != tc.wantClosed {
				t.Fatalf("closed %d connections, want %d", closed, tc.wantClosed)
			}
			if reclaims != 1+min(1, tc.wantClosed) {
				t.Fatalf("unexpected reclaim count %d", reclaims)
			}
		})
	}
}

func TestIOSWatchdogReclassifiesAfterGCAndResumesBackgroundWork(t *testing.T) {
	p := newOOMPolicy(40<<20, "ios")
	w := newOOMWatchdog(p)
	defer w.cancel()
	t.Cleanup(memorypressure.Reset)
	now := time.Now()
	unexpectedGC := func() oomReading {
		t.Fatal("unexpected GC at warning")
		return oomReading{}
	}
	if got := w.evaluateIOS(p, now, oomReading{29 << 20, 8 << 20}, unexpectedGC); got != oomPressureWarning || !memorypressure.BackgroundPaused() {
		t.Fatal("low headroom failed to pause background tasks")
	}
	got := w.evaluateIOS(p, now.Add(time.Second), oomReading{29 << 20, 0}, func() oomReading {
		if !memorypressure.BackgroundPaused() {
			t.Fatal("expected admission gates before reclaim")
		}
		return oomReading{28 << 20, 14 << 20}
	})
	if got != oomPressureNormal || memorypressure.BackgroundPaused() {
		t.Fatal("recovery after GC failed to release admission gates")
	}
}

func TestIOSReclaimsWhenCooldownExpiresWithinNewCriticalEpisode(t *testing.T) {
	p := newOOMPolicy(40<<20, "ios")
	w := newOOMWatchdog(p)
	defer w.cancel()
	t.Cleanup(memorypressure.Reset)
	start := time.Now()
	calls := 0
	for i := range 9 {
		w.evaluateIOS(p, start.Add(time.Duration(i)*time.Second), oomReading{38 << 20, 1 << 20}, func() oomReading {
			calls++
			if i == 0 {
				return oomReading{25 << 20, 20 << 20}
			}
			return oomReading{0, -1}
		})
	}
	if calls != 2 || oomPressure(w.state.Load()) != oomPressureCritical {
		t.Fatalf("got %d collections and level %d, want two collections and continued pacing", calls, w.state.Load())
	}
}

func TestIOSCloseErrorsCannotExhaustConnections(t *testing.T) {
	p := newOOMPolicy(40<<20, "ios")
	w := newOOMWatchdog(p)
	defer w.cancel()
	t.Cleanup(memorypressure.Reset)
	attempted := 0
	for range 8 {
		c := joinMonitoredTestConnection(t)
		c.onClose = func() error { attempted++; return errors.New("underlying socket already closed") }
	}
	start := time.Now()
	for i := range 45 {
		reading := oomReading{(36 + uint64(i)) << 20, 0}
		w.evaluateIOS(p, start.Add(time.Duration(i)*time.Second), reading, func() oomReading { return reading })
	}
	if attempted != 2 {
		t.Fatalf("attempted %d closes on underlying errors, want 2", attempted)
	}
}

func TestIOSRechecksIdleCountersImmediatelyBeforeClosing(t *testing.T) {
	var conns []*monitoredTestConnection
	closed := 0
	for range 6 {
		c := joinMonitoredTestConnection(t)
		conns = append(conns, c)
		c.onClose = func() error {
			closed++
			for _, other := range conns {
				other.info.DownloadTotal.Add(1)
			}
			return nil
		}
	}
	var sample connectionActivitySample
	sample.sample(statistic.DefaultManager, time.Now())
	sample.closeIdle(statistic.DefaultManager)
	if closed != 1 {
		t.Fatalf("closed %d connections after traffic resumed, want 1", closed)
	}
}

func TestIOSWatchdogStopResetsOutstandingReservations(t *testing.T) {
	p := newOOMPolicy(40<<20, "ios")
	w := newOOMWatchdog(p)
	reading := oomReading{36 << 20, 0}
	w.evaluateIOS(p, time.Now(), reading, func() oomReading { return reading })
	first, _ := memorypressure.ReserveSession()
	first.Wait()
	queued, ok := memorypressure.ReserveSession()
	if !ok {
		t.Fatal("expected queued new session")
	}
	go w.run()
	w.stop()
	if queued.Wait() || memorypressure.BackgroundPaused() {
		t.Fatal("stopped tunnel left admission state live")
	}
}
