package libmihomo

import (
	"encoding/json"
	"math"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	C "github.com/metacubex/mihomo/constant"
	"github.com/metacubex/mihomo/tunnel/statistic"
)

func trafficTestConnection(id byte, start time.Time, up, down int64) *statistic.TrackerInfo {
	c := &statistic.TrackerInfo{
		Start: start, Chain: C.Chain{"Tokyo", "Asia", "Streaming"},
		Rule: "DomainSuffix", RulePayload: "private.example",
		Metadata: &C.Metadata{Type: C.TUN, Host: "Video.Private.Example."},
	}
	c.UUID[0] = id
	c.UploadTotal.Store(up)
	c.DownloadTotal.Store(down)
	return c
}

func trafficTestRows(rows ...*statistic.TrackerInfo) trafficTrackers {
	return func(visit func(*statistic.TrackerInfo) bool) {
		for _, row := range rows {
			if !visit(row) {
				break
			}
		}
	}
}

func TestTrafficAnalysisDeltas(t *testing.T) {
	base := time.Date(2026, 12, 7, 14, 59, 55, 0, time.UTC)
	s := trafficSampler{}
	row := trafficTestConnection(1, base.Add(-time.Minute), 200, 300)
	step := func(n int, total trafficBytes, rows ...*statistic.TrackerInfo) {
		t.Helper()
		s.record(base.Add(time.Duration(n)*time.Second), total, "work", "wifi", trafficTestRows(rows...))
	}
	step(0, trafficBytes{300, 400}, row)
	row.UploadTotal.Store(245)
	row.DownloadTotal.Store(355)
	step(5, trafficBytes{400, 500}, row, row)
	step(10, trafficBytes{400, 500}, row)
	if s.day.Hours[14].Up != 0 || s.day.Hours[15] != (trafficBytes{100, 100}) {
		t.Fatalf("hour totals = %+v", s.day.Hours)
	}
	for k, name := range map[string]string{"node": "Tokyo", "group": "Streaming", "rule": "DomainSuffix", "route": "proxy"} {
		if m := s.day.Breakdown[k]; len(m) != 1 || m[name] != (trafficBytes{45, 55}) {
			t.Fatalf("%s = %+v", k, m)
		}
	}
	if s.day.Breakdown["network"]["wifi"].Down != 100 || s.day.Breakdown["profile"]["work"].Up != 100 {
		t.Fatalf("whole-tunnel dimensions: %+v", s.day.Breakdown)
	}
	if b, _ := json.Marshal(s.day); strings.Contains(strings.ToLower(string(b)), "private.example") {
		t.Fatal("a host or raw domain rule was recorded without consent")
	}
	step(15, trafficBytes{410, 510})
	row.DownloadTotal.Store(480)
	step(20, trafficBytes{420, 520}, row) // Reappearing old ID must not re-credit its lifetime bytes.
	row.DownloadTotal.Store(5)
	step(25, trafficBytes{425, 10}, row) // Independent reset.
	if got := s.day.Breakdown["node"]["Tokyo"]; got != (trafficBytes{45, 60}) {
		t.Fatalf("reappearing or reset tracker: %+v", got)
	}
	if got := s.day.Hours[15]; got != (trafficBytes{125, 130}) {
		t.Fatalf("single counter reset inflated the other direction: %+v", got)
	}
}

func TestTrafficAnalysisNewConnectionsAndLimits(t *testing.T) {
	base := time.Now()
	s := trafficSampler{}
	s.day.Consent = "enabled"
	s.record(base, trafficBytes{}, "", "", trafficTestRows())
	direct := trafficTestConnection(2, base.Add(time.Second), 8, 40)
	direct.Chain = C.Chain{"DIRECT"}
	direct.Rule, direct.RulePayload = "RuleSet", "Media"
	inner := trafficTestConnection(3, direct.Start, 888, 999)
	inner.Metadata.Type = C.INNER
	s.record(base.Add(5*time.Second), trafficBytes{10, 31}, "p", "cellular", trafficTestRows(inner, direct))
	for k, name := range map[string]string{"domain": "video.private.example", "route": "direct", "rule": "RuleSet · Media"} {
		if got := s.day.Breakdown[k][name]; got != (trafficBytes{8, 31}) {
			t.Fatalf("unexpected %s %q: %+v", k, name, got)
		}
	}
	for _, name := range []string{"10.0.1.2", "fe80::1", "https://user:pw@example.com", "a/b", "", "a b"} {
		if trafficDomain(name) != "" {
			t.Errorf("accepted %q", name)
		}
	}
	for i := range 4000 {
		s.day.add("domain", time.Unix(int64(i), 0).UTC().String(), trafficBytes{1, 2})
	}
	if len(s.day.Breakdown["domain"]) != trafficDimensionLimit+1 || s.day.Breakdown["domain"][""].Up == 0 {
		t.Fatal("overflow keys are not bounded and grouped")
	}
	if got := (trafficBytes{math.MaxInt64, 0}).plus(trafficBytes{1, 5}); got != (trafficBytes{math.MaxInt64, 5}) {
		t.Fatalf("overflow = %+v", got)
	}
}

func TestTrafficConsentAndResetRetirePendingWrites(t *testing.T) {
	dir := t.TempDir()
	if err := ConfigureTrafficAnalysis(dir, true, false); err != nil {
		t.Fatal(err)
	}
	policy, err := readTrafficPolicy(dir)
	if err != nil || policy.Consent == "" {
		t.Fatalf("enable: %+v %v", policy, err)
	}
	day := trafficDay{trafficPolicy: policy, Day: "2026-05-10"}
	day.add("domain", "private.example", trafficBytes{10, 20})
	day.add("node", "Sample", trafficBytes{10, 20})
	if err := day.save(dir); err != nil {
		t.Fatal(err)
	}
	file := filepath.Join(dir, day.Day+".json")
	if err := ConfigureTrafficAnalysis(dir, false, false); err != nil {
		t.Fatal(err)
	}
	if err := day.save(dir); err != nil {
		t.Fatal(err)
	}
	if b, err := os.ReadFile(file); err != nil || strings.Contains(string(b), "private.example") || !strings.Contains(string(b), "Sample") {
		t.Fatalf("disabling must redact only domains: %s %v", b, err)
	}
	if err := ConfigureTrafficAnalysis(dir, true, false); err != nil {
		t.Fatal(err)
	}
	if err := day.save(dir); err != nil {
		t.Fatal(err)
	}
	if b, _ := os.ReadFile(file); strings.Contains(string(b), "private.example") {
		t.Fatal("re-enabling restored stale domains")
	}
	if err := ConfigureTrafficAnalysis(dir, true, true); err != nil {
		t.Fatal(err)
	}
	if err := day.save(dir); err != nil {
		t.Fatal(err)
	}
	if _, err := os.Stat(file); !os.IsNotExist(err) {
		t.Fatalf("reset resurrected stale data: %v", err)
	}
}

// Use an isolated mihomo manager so this also exercises its live range and
// cumulative counters without altering any package-global tunnel session.
type trafficTestTracker struct {
	statistic.Tracker
	info *statistic.TrackerInfo
}

func (c trafficTestTracker) ID() string                   { return c.info.UUID.String() }
func (c trafficTestTracker) Info() *statistic.TrackerInfo { return c.info }

func TestTrafficArchiveRollsDaysAndRequiresFreshConsent(t *testing.T) {
	manager := &statistic.Manager{}
	dir := t.TempDir()
	c := trafficCollector{dir: dir}
	now := time.Date(2026, 12, 1, 23, 59, 53, 0, time.UTC)
	tracker := trafficTestConnection(4, now.Add(-time.Minute), 0, 0)
	manager.Join(trafficTestTracker{info: tracker})
	old := filepath.Join(dir, "2026-11-01.json")
	if err := os.WriteFile(old, []byte("{}"), 0600); err != nil {
		t.Fatal(err)
	}
	c.sample(manager, now, false)
	if _, err := os.Stat(old); !os.IsNotExist(err) {
		t.Fatalf("expired data remains: %v", err)
	}
	step := func(second int, delta int64, final bool) {
		manager.PushUploaded(delta)
		tracker.UploadTotal.Add(delta)
		c.sample(manager, now.Add(time.Duration(second)*time.Second), final)
	}
	step(5, 12, false)
	if err := ConfigureTrafficAnalysis(dir, true, false); err != nil {
		t.Fatal(err)
	}
	step(10, 20, false) // Spans both midnight and the privacy setting.
	step(15, 25, true)
	for _, tc := range []struct {
		day            string
		hour           int
		total, domains int64
	}{
		{"2026-12-01", 23, 12, 0},
		{"2026-12-02", 0, 45, 25},
	} {
		var day trafficDay
		if err := readTrafficJSON(filepath.Join(dir, tc.day+".json"), &day); err != nil {
			t.Fatal(err)
		}
		if day.Hours[tc.hour].Up != tc.total || day.Breakdown["node"]["Tokyo"].Up != tc.total ||
			day.Breakdown["domain"]["video.private.example"].Up != tc.domains {
			t.Fatalf("wrong totals for %s: %+v", tc.day, day)
		}
	}
	// Restoring the same day's archive after a restart cannot double count
	// lifetime totals. Clearing during a session also needs a fresh baseline.
	c = trafficCollector{dir: dir}
	step(20, 0, false)
	step(25, 5, true)
	if c.day.Hours[0].Up != 50 {
		t.Fatalf("restored %d", c.day.Hours[0].Up)
	}
	if err := ConfigureTrafficAnalysis(dir, true, true); err != nil {
		t.Fatal(err)
	}
	step(30, 5, false)
	step(35, 7, true)
	if c.day.Hours[0].Up != 7 || c.day.Breakdown["domain"]["video.private.example"].Up != 7 {
		t.Fatalf("reset: %+v", c.day)
	}
}

func TestTrafficTrackerStorageBounded(t *testing.T) {
	var s trafficSampler
	now := time.Now()
	s.record(now, trafficBytes{}, "", "", trafficTestRows())
	rows := make([]*statistic.TrackerInfo, 0, 2*trafficTrackerLimit)
	for i := range cap(rows) {
		row := trafficTestConnection(byte(i), now.Add(time.Second), 1, 0)
		row.UUID[1] = byte(i >> 8)
		rows = append(rows, row)
	}
	s.record(now.Add(5*time.Second), trafficBytes{Up: 2048}, "", "", trafficTestRows(rows...))
	if len(s.previous) != trafficTrackerLimit || s.day.Breakdown["node"]["Tokyo"].Up != trafficTrackerLimit {
		t.Fatalf("tracker cap not applied: %d", len(s.previous))
	}
	s.record(now.Add(10*time.Second), trafficBytes{Up: 4096}, "", "", trafficTestRows(rows[trafficTrackerLimit:]...))
	if s.day.Breakdown["node"]["Tokyo"].Up != trafficTrackerLimit {
		t.Fatal("old unobserved trackers were counted as new")
	}
}
