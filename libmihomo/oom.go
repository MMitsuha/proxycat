package libmihomo

import (
	"context"
	"runtime"
	runtimeDebug "runtime/debug"
	"runtime/metrics"
	"sync"
	"sync/atomic"
	"time"

	"github.com/metacubex/mihomo/common/memorypressure"
	"github.com/metacubex/mihomo/log"
	smemory "github.com/metacubex/sing/common/memory"
)

// OOM watchdog for the Network Extension process.
//
// iOS jetsam compares a process' phys_footprint against an undocumented
// per-process budget. Swift estimates that budget as
// footprint + os_proc_available_memory() at tunnel start and passes it through
// SetMemoryLimit. On iOS, cap that estimate at 45 MiB to leave room for
// allocation spikes when the system budget is higher. The Go side then:
//
//  1. Configure a soft runtime memory limit before the trigger point so GC
//     starts working harder before jetsam.
//  2. Poll phys_footprint inside the extension process; this keeps the guard
//     independent of Swift dispatch-source delivery.
//  3. On iOS, pause optional work at warning and pace new sessions at critical.
//     Reclaim unused memory before considering a bounded batch of idle flows.

const (
	defaultMemoryLimit  = 45 * 1024 * 1024
	defaultMemorySafety = 5 * 1024 * 1024
	tunnelGCPercent     = 50

	oomFastPoll = 100 * time.Millisecond
	oomWarnPoll = 1 * time.Second
	oomSlowPoll = 10 * time.Second
)

type oomPressure uint8

const (
	oomPressureNormal oomPressure = iota
	oomPressureWarning
	oomPressureCritical
)

type oomPolicy struct {
	limit     uint64
	safety    uint64
	warnAt    uint64
	triggerAt uint64
	ios       bool
}

type oomWatchdog struct {
	ctx    context.Context
	cancel context.CancelFunc
	done   chan struct{}
	wake   chan struct{}

	resetPoll atomic.Bool

	policyMu sync.RWMutex
	policy   oomPolicy

	state            atomic.Uint32       // oomPressure
	ios              iosPressureResponse // owned by run
	connectionReport sync.Once

	previousMemoryLimit int64
	previousGCPercent   int
}

var (
	memoryLimitMu sync.Mutex
	killer        atomic.Pointer[oomWatchdog]
	memoryLimit   int64 // 0 means use defaultMemoryLimit
)

// SetMemoryLimit configures the per-process memory budget (bytes) used by the
// OOM watchdog. Pass 0 to use the default of 45 MiB. iOS estimates are capped
// at that default. Calls made while the watchdog is running take effect immediately.
func SetMemoryLimit(limit int64) {
	if limit < 0 {
		limit = 0
	}
	memoryLimitMu.Lock()
	defer memoryLimitMu.Unlock()
	memoryLimit = limit

	policy := newOOMPolicy(limit, runtime.GOOS)
	memBudget.Store(int64(policy.limit))
	if watchdog := killer.Load(); watchdog != nil {
		watchdog.updatePolicy(policy)
	}
}

// MemoryUsage returns the process phys_footprint in bytes. It is the same
// value iOS jetsam compares to the per-process memory budget.
func MemoryUsage() int64 {
	return int64(smemory.Total())
}

// NotifyMemoryPressure asks the watchdog to check the current process footprint
// immediately when the OS delivers a warning or critical pressure event.
func NotifyMemoryPressure() {
	if watchdog := killer.Load(); watchdog != nil {
		select {
		case watchdog.wake <- struct{}{}:
		default:
		}
	}
}

// resetOOMPoll resets the watchdog polling interval back to oomFastPoll and
// triggers an immediate evaluation. Call when Start or Reload completes so
// backoff accumulated during startup does not leave the watchdog blind as
// traffic begins flowing.
func resetOOMPoll() {
	if watchdog := killer.Load(); watchdog != nil {
		watchdog.resetPollInterval()
	}
}

func (w *oomWatchdog) resetPollInterval() {
	w.resetPoll.Store(true)
	select {
	case w.wake <- struct{}{}:
	default:
	}
}

func startOOMKiller() {
	memoryLimitMu.Lock()
	defer memoryLimitMu.Unlock()
	if killer.Load() != nil {
		return
	}

	policy := newOOMPolicy(memoryLimit, runtime.GOOS)
	watchdog := newOOMWatchdog(policy)
	goLimit := policy.goMemoryLimit(smemory.Total(), goMemoryUsage())
	watchdog.previousMemoryLimit = runtimeDebug.SetMemoryLimit(goLimit)
	watchdog.previousGCPercent = runtimeDebug.SetGCPercent(tunnelGCPercent)
	killer.Store(watchdog)
	memBudget.Store(int64(policy.limit))
	log.Infoln("[OOM] watchdog armed: limit=%dMB warn=%dMB trigger=%dMB Go=%dMB",
		policy.limit/1024/1024,
		policy.warnAt/1024/1024,
		policy.triggerAt/1024/1024,
		goLimit/1024/1024,
	)

	go watchdog.run()
}

func stopOOMKiller() {
	memoryLimitMu.Lock()
	defer memoryLimitMu.Unlock()
	watchdog := killer.Swap(nil)
	if watchdog == nil {
		return
	}
	watchdog.stop()
	runtimeDebug.SetMemoryLimit(watchdog.previousMemoryLimit)
	runtimeDebug.SetGCPercent(watchdog.previousGCPercent)
}

func newOOMWatchdog(policy oomPolicy) *oomWatchdog {
	ctx, cancel := context.WithCancel(context.Background())
	watchdog := &oomWatchdog{
		ctx:    ctx,
		cancel: cancel,
		done:   make(chan struct{}),
		wake:   make(chan struct{}, 1),
		policy: policy,
	}
	watchdog.state.Store(uint32(oomPressureNormal))
	return watchdog
}

func (w *oomWatchdog) stop() {
	w.cancel()
	<-w.done
}

func (w *oomWatchdog) updatePolicy(policy oomPolicy) {
	w.policyMu.Lock()
	w.policy = policy
	w.policyMu.Unlock()
	goLimit := policy.goMemoryLimit(smemory.Total(), goMemoryUsage())
	runtimeDebug.SetMemoryLimit(goLimit)
	log.Infoln("[OOM] watchdog budget updated: limit=%dMB warn=%dMB trigger=%dMB Go=%dMB",
		policy.limit/1024/1024,
		policy.warnAt/1024/1024,
		policy.triggerAt/1024/1024,
		goLimit/1024/1024,
	)
}

func (w *oomWatchdog) currentPolicy() oomPolicy {
	w.policyMu.RLock()
	defer w.policyMu.RUnlock()
	return w.policy
}

func (w *oomWatchdog) run() {
	defer close(w.done)
	if w.currentPolicy().ios {
		defer memorypressure.Reset()
	}

	timer := time.NewTimer(oomFastPoll)
	defer timer.Stop()

	interval := oomFastPoll
	for {
		select {
		case <-w.ctx.Done():
			return
		case <-timer.C:
		case <-w.wake:
		}
		reset := w.resetPoll.Swap(false)
		pressure := w.evaluate(w.currentPolicy(), smemory.Total())
		interval = nextOOMIntervalAfter(interval, pressure, reset)
		timer.Reset(interval)
	}
}

func nextOOMIntervalAfter(current time.Duration, pressure oomPressure, reset bool) time.Duration {
	if reset && pressure == oomPressureNormal {
		return oomFastPoll
	}
	return nextOOMInterval(current, pressure)
}

func (w *oomWatchdog) evaluate(policy oomPolicy, usage uint64) oomPressure {
	if policy.ios {
		return w.evaluateIOS(policy, time.Now(), oomReading{usage, readSystemHeadroom()}, reclaimIOSMemory)
	}
	previous := oomPressure(w.state.Load())
	next := policy.classify(previous, usage)
	if next == oomPressureCritical && previous != oomPressureCritical {
		next = respondToMemoryPressure(policy, usage)
	}
	w.state.Store(uint32(next))
	return next
}

func newOOMPolicy(limit int64, platform string) oomPolicy {
	if limit <= 0 {
		limit = defaultMemoryLimit
	}
	if platform == "ios" {
		limit = min(limit, defaultMemoryLimit)
	}
	budget := uint64(limit)
	safety := uint64(defaultMemorySafety)
	if maxSafety := budget / 4; safety > maxSafety {
		safety = maxSafety
	}

	return oomPolicy{
		limit:     budget,
		safety:    safety,
		warnAt:    saturatingSub(budget, 2*safety),
		triggerAt: saturatingSub(budget, safety),
		ios:       platform == "ios",
	}
}

// Go's soft limit covers total runtime memory minus released heap pages. Reserve
// the measured excess footprint for the rest of the extension. If the process
// already exceeds the warning threshold, avoid allowing further Go growth or
// requesting an unattainable near-zero heap because native allocations are high.
func (p oomPolicy) goMemoryLimit(footprint, goUsage uint64) int64 {
	native := saturatingSub(footprint, goUsage)
	target := saturatingSub(p.warnAt, native)
	return int64(max(target, min(goUsage, p.warnAt)))
}

func goMemoryUsage() uint64 {
	samples := [...]metrics.Sample{
		{Name: "/memory/classes/total:bytes"},
		{Name: "/memory/classes/heap/released:bytes"},
	}
	metrics.Read(samples[:])
	return samples[0].Value.Uint64() - samples[1].Value.Uint64()
}

func (p oomPolicy) classify(previous oomPressure, usage uint64) oomPressure {
	// Keep a sustained episode latched between the trigger and the warning
	// threshold. A normal working set can then re-arm the next response.
	if previous == oomPressureCritical && usage >= p.warnAt {
		return oomPressureCritical
	}
	if usage >= p.triggerAt {
		return oomPressureCritical
	}
	if usage >= p.warnAt {
		return oomPressureWarning
	}
	return oomPressureNormal
}

func nextOOMInterval(current time.Duration, pressure oomPressure) time.Duration {
	switch pressure {
	case oomPressureCritical:
		return oomFastPoll
	case oomPressureWarning:
		return oomWarnPoll
	default:
		if current < oomFastPoll {
			current = oomFastPoll
		}
		next := current * 2
		if next > oomSlowPoll {
			next = oomSlowPoll
		}
		return next
	}
}

func respondToMemoryPressure(policy oomPolicy, usage uint64) oomPressure {
	log.Warnln("[OOM] pressure critical: usage=%dMB/%dMB — releasing unused memory",
		usage/1024/1024,
		policy.limit/1024/1024,
	)

	runtimeDebug.FreeOSMemory()
	if after := smemory.Total(); after > 0 && after < policy.triggerAt {
		return policy.classify(oomPressureNormal, after)
	}
	if closed := CloseAllConnections(); closed > 0 {
		log.Warnln("[OOM] closed %d active connections", closed)
		runtimeDebug.FreeOSMemory()
	}
	return oomPressureCritical
}

func saturatingSub(a, b uint64) uint64 {
	if a < b {
		return 0
	}
	return a - b
}
