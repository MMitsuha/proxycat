package libmihomo

import (
	"math"
	"net/netip"
	"strings"
	"sync/atomic"
	"time"

	C "github.com/metacubex/mihomo/constant"
	"github.com/metacubex/mihomo/tunnel/statistic"
)

// A single pass over live trackers. Do not copy metadata, hold trackers open,
// or serialize /connections into the extension's tightly limited heap.
const (
	trafficTrackerLimit   = 512
	trafficDimensionLimit = 128
)

var (
	trafficProfileID atomicString
	trafficNetwork   atomicString
	trafficAdapters  atomic.Pointer[map[string]string]
)

// SetTrafficAnalysisNetwork records only the existing path monitor's class.
func SetTrafficAnalysisNetwork(kind string) {
	switch kind {
	case "wifi", "cellular", "wired":
	default:
		kind = "other"
	}
	trafficNetwork.Store(kind)
}

// Also recognize custom names for direct adapters. Do not retain the proxy
// objects from a successful configuration after a reload.
func setTrafficAdapters(proxies map[string]C.Proxy) {
	routes := map[string]string{"DIRECT": "direct", "REJECT": "reject", "REJECT-DROP": "reject"}
	for name, proxy := range proxies {
		if len(routes) >= trafficDimensionLimit {
			break
		}
		if proxy == nil || len(name) > 256 {
			continue
		}
		switch proxy.Type() {
		case C.Direct:
			routes[name] = "direct"
		case C.Reject, C.RejectDrop:
			routes[name] = "reject"
		}
	}
	trafficAdapters.Store(&routes)
}

type trafficBytes struct {
	Up   int64 `json:"up"`
	Down int64 `json:"down"`
}

func (b trafficBytes) plus(other trafficBytes) trafficBytes {
	return trafficBytes{b.Up + min(math.MaxInt64-b.Up, other.Up), b.Down + min(math.MaxInt64-b.Down, other.Down)}
}

// A counter rolling back in one direction never credits the lifetime
// total of the other. Each new process starts with a fresh baseline.
func (b trafficBytes) since(old trafficBytes) trafficBytes {
	if b.Up >= old.Up {
		b.Up -= old.Up
	}
	if b.Down >= old.Down {
		b.Down -= old.Down
	}
	return b
}

type trafficDay struct {
	trafficPolicy
	Day       string                             `json:"day"`
	Hours     [24]trafficBytes                   `json:"hours"`
	Breakdown map[string]map[string]trafficBytes `json:"breakdown"`
}

func (d *trafficDay) add(dimension, name string, delta trafficBytes) {
	if d.Breakdown == nil {
		d.Breakdown = make(map[string]map[string]trafficBytes)
	}
	values := d.Breakdown[dimension]
	if values == nil {
		values = make(map[string]trafficBytes)
		d.Breakdown[dimension] = values
	}
	// Empty is the overflow bucket and cannot collide with a real label.
	if _, exists := values[name]; !exists {
		if len(values) >= trafficDimensionLimit || len(name) > 256 {
			name = ""
		} else {
			// Metadata may point inside a much larger string.
			name = strings.Clone(name)
		}
	}
	values[name] = values[name].plus(delta)
}

type trafficTrackers func(visit func(*statistic.TrackerInfo) bool)

type trafficSampler struct {
	day            trafficDay
	last           time.Time
	total          trafficBytes
	previous, next map[[16]byte]trafficBytes
	skipDomains    bool
}

// Whole-tunnel dimensions use the manager's cumulative counters. A connection
// can disappear between polls, so never estimate those totals by adding rows.
func (s *trafficSampler) record(now time.Time, total trafficBytes, profile, network string, trackers trafficTrackers) {
	if total.Up < 0 || total.Down < 0 {
		return
	}
	delta := total.since(s.total)
	if s.last.IsZero() {
		delta = trafficBytes{}
	} else if delta != (trafficBytes{}) {
		h := now.Hour()
		s.day.Hours[h] = s.day.Hours[h].plus(delta)
		s.day.add("profile", profile, delta)
		s.day.add("network", network, delta)
	}
	if s.next == nil {
		s.next = make(map[[16]byte]trafficBytes)
	}
	clear(s.next)
	// Some internal trackers do not push bytes to the manager. Bound the
	// sum of credited connection deltas to the observed per-direction delta.
	budget := delta
	routes := trafficAdapters.Load()
	trackers(func(info *statistic.TrackerInfo) bool {
		if info == nil || info.Metadata == nil || info.Metadata.Type == C.INNER {
			return true
		}
		if _, seen := s.next[info.UUID]; seen {
			return true
		}
		current := trafficBytes{info.UploadTotal.Load(), info.DownloadTotal.Load()}
		if current.Up < 0 || current.Down < 0 {
			return true
		}
		s.next[info.UUID] = current
		more := len(s.next) < trafficTrackerLimit
		old, known := s.previous[info.UUID]
		// Missing in the previous bounded pass does not imply new. Only
		// credit the first totals for connections born since that pass.
		if !known && (!info.Start.After(s.last) || info.Start.After(now)) {
			return more
		}
		b := current.since(old)
		b.Up, b.Down = min(b.Up, budget.Up), min(b.Down, budget.Down)
		if b == (trafficBytes{}) {
			return more
		}
		budget.Up -= b.Up
		budget.Down -= b.Down

		if node := info.Chain.Last(); node != "" {
			route := "proxy"
			if routes != nil && (*routes)[node] != "" {
				route = (*routes)[node]
			} else if node == "DIRECT" {
				route = "direct"
			}
			s.day.add("node", node, b)
			s.day.add("route", route, b)
			// Nested groups are a single path, attribute to the outer
			// (rule-selected) group exactly once.
			if len(info.Chain) > 1 {
				s.day.add("group", info.Chain[len(info.Chain)-1], b)
			}
		}
		if info.Rule != "" {
			s.day.add("rule", trafficRule(info), b)
		}
		if s.day.Consent != "" && !s.skipDomains {
			if host := trafficDomain(info.Metadata.RuleHost()); host != "" {
				s.day.add("domain", host, b)
			}
		}
		return more
	})
	s.previous, s.next = s.next, s.previous
	s.last, s.total = now, total
	s.skipDomains = false
}

// Keep named sets and non-identifying rule values. Raw domain rules, paths,
// addresses, users and compound expressions must never leak via the rule tab.
func trafficRule(info *statistic.TrackerInfo) string {
	switch info.Rule {
	case "RuleSet", "GeoSite", "GeoIP", "IPASN", "Network", "DstPort", "InType":
		if info.RulePayload != "" && len(info.RulePayload) <= 200 {
			return info.Rule + " · " + info.RulePayload
		}
	}
	return info.Rule
}

func trafficDomain(raw string) string {
	host := strings.TrimSuffix(raw, ".")
	if len(host) == 0 || len(host) > 253 {
		return ""
	}
	if _, err := netip.ParseAddr(host); err == nil {
		return ""
	}
	for _, c := range host {
		if c != '.' && c != '-' && c != '_' && !(c >= 'a' && c <= 'z') && !(c >= 'A' && c <= 'Z') && !(c >= '0' && c <= '9') {
			return ""
		}
	}
	return strings.ToLower(host)
}
