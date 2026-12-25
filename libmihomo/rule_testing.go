package libmihomo

import (
	"bytes"
	"encoding/json"
	"errors"
	"net/netip"
	"net/url"
	"path"
	"strconv"
	"strings"
	"time"

	"github.com/dlclark/regexp2"
	"github.com/metacubex/mihomo/common/utils"
	"github.com/metacubex/mihomo/component/trie"
	C "github.com/metacubex/mihomo/constant"
	"github.com/metacubex/mihomo/rules"
	"github.com/metacubex/mihomo/rules/common"
	"golang.org/x/net/idna"
)

type ruleTestInput struct {
	Destination string `json:"destination"`
	Network     string `json:"network"`
	Port        string `json:"port"`
}

type ruleTestLocation struct {
	Line     int    `json:"line"`
	Scope    string `json:"scope,omitempty"`
	Position int    `json:"position"` // One-based within the profile or the combined module rules.
	Module   bool   `json:"module"`
	Text     string `json:"text"`
}

type ruleTestIssue struct {
	Reason string           `json:"reason"`
	Rule   ruleTestLocation `json:"rule"`
}

type ruleTestStep struct {
	Rule   ruleTestLocation `json:"rule"`
	Reason string           `json:"reason"`
}

type ruleTestResult struct {
	Trace   []ruleTestStep    `json:"trace,omitempty"`
	Address string            `json:"address,omitempty"`
	Error   string            `json:"error,omitempty"`
	Host    string            `json:"host"`
	Port    uint16            `json:"port"`
	Mode    string            `json:"mode"`
	Policy  string            `json:"policy"`
	Group   bool              `json:"group"`
	Match   *ruleTestLocation `json:"match,omitempty"`
	Issues  []ruleTestIssue   `json:"issues"`
}

type simulationCase struct {
	ruleTestInput
	Metadata map[string]string `json:"metadata"`
}

type simulationBatch struct {
	Cases       []simulationCase `json:"cases"`
	ProfileID   string           `json:"profileID"`
	Trace       bool             `json:"trace"`
	ResolvedIPs []string         `json:"resolvedIPs"`
}

// RunRuleTests only reads local snapshots; DNS is opt-in and belongs to the
// host. Keep the original array format for callers that do not need options.
func RunRuleTests(profile string, modulesJSON, casesJSON []byte) ([]byte, error) {
	var batch simulationBatch
	var input any = &batch
	if bytes.HasPrefix(bytes.TrimSpace(casesJSON), []byte("[")) {
		input = &batch.Cases
	}
	if json.Unmarshal(casesJSON, input) != nil || len(batch.Cases) == 0 || len(batch.ResolvedIPs) > 0 && len(batch.ResolvedIPs) != len(batch.Cases) {
		return nil, errors.New("invalid rule test cases")
	}
	inputs := batch.Cases
	startMu.Lock()
	raw, err := decodeMobileProfile([]byte(profile))
	startMu.Unlock()
	if err != nil {
		return nil, err
	}
	data := newRuleTestData(raw.RawConfig, batch.ProfileID)
	defer data.close()
	profileCount := len(raw.Rule)
	if len(modulesJSON) > 0 {
		if _, err := decodeModuleCatalog(bytes.NewReader(modulesJSON), raw.RawConfig); err != nil {
			return nil, err
		}
	}
	moduleCount := len(raw.Rule) - profileCount
	groups := map[string]bool{"GLOBAL": true}
	for _, group := range raw.ProxyGroup {
		name, _ := group["name"].(string)
		groups[name] = true
	}
	rematch := make(map[string]bool)
	for _, node := range raw.Proxy {
		if node["type"] == "rematch" {
			name, _ := node["name"].(string)
			rematch[name] = true
		}
	}

	// Only use unambiguous local addresses. Never pick a random address from
	// a list, query the system resolver, or read the live tunnel's host map.
	hosts := trie.New[netip.Addr]()
	_ = hosts.Insert("localhost", netip.MustParseAddr("127.0.0.1"))
	for domain, value := range raw.Hosts {
		if value == nil {
			return nil, errors.New("invalid host mapping")
		}
		var ip netip.Addr
		if values, err := utils.ToStringSlice(value); err == nil && len(values) == 1 {
			ip, _ = netip.ParseAddr(values[0])
		}
		_ = hosts.Insert(domain, ip.Unmap())
	}
	results := make([]ruleTestResult, len(inputs))
	metadata := make([]C.Metadata, len(inputs))
	var pending []int
	resolved := make([]netip.Addr, len(inputs))
	lines := ruleTestLines(profile)
	for i, input := range inputs {
		r := &results[i]
		r.Mode, r.Issues = raw.Mode.String(), []ruleTestIssue{}
		r.Host, r.Error = input.parse(&metadata[i])
		if r.Error != "" {
			continue
		}
		if !input.applyMetadata(&metadata[i]) {
			r.Error = "metadata"
			continue
		}
		if len(batch.ResolvedIPs) > 0 && batch.ResolvedIPs[i] != "" {
			ip, err := netip.ParseAddr(batch.ResolvedIPs[i])
			if err != nil || ip.Zone() != "" {
				r.Error = "metadata"
				continue
			}
			resolved[i] = ip.Unmap()
		}
		r.Port = metadata[i].DstPort
		if r.Mode != "rule" {
			r.Policy = strings.ToUpper(r.Mode)
			r.Group = groups[r.Policy]
			continue
		}
		if metadata[i].Host != "" && !metadata[i].DstIP.IsValid() {
			if host := hosts.Search(metadata[i].Host); host != nil {
				metadata[i].DstIP = host.Data()
			}
		}
		r.Policy = "DIRECT" // mihomo's fallback when no rule matches.
		pending = append(pending, i)
	}
	// Compile each top-level rule once, then discard it after the last
	// pending test. Long profiles do not require a retained compiled copy.
	visiting := make(map[string]bool)
	var walk func([]string, string, []int, int) ([]int, error)
	walk = func(entries []string, scope string, active []int, depth int) ([]int, error) {
		visiting[scope] = true
		defer delete(visiting, scope)
		for index, line := range entries {
			if len(active) == 0 {
				break
			}
			kind, payload, target, params := common.ParseRulePayload(line, true)
			if target == "" {
				return nil, errors.New("missing rule target")
			}
			location := ruleTestLocation{Position: index + 1, Text: line, Scope: scope}
			if scope == "" {
				location.Module = index < moduleCount
				if !location.Module {
					location.Position -= moduleCount
				}
			}
			if !location.Module && location.Position <= len(lines[scope]) {
				location.Line = lines[scope][location.Position-1]
			}
			var check ruleTestCheck
			if kind == "SUB-RULE" {
				if _, exists := raw.SubRules[target]; !exists || visiting[target] || depth >= 16 || len(payload) < 3 || payload[0] != '(' || payload[len(payload)-1] != ')' {
					check = unknownRuleTest("unsupported")
				} else {
					k, p, _, args := common.ParseRulePayload(payload[1:len(payload)-1], false)
					check = newRuleTestCheck(k, p, args, 0, data)
				}
			} else {
				check = newRuleTestCheck(kind, payload, params, 0, data)
			}
			next := active[:0]
			var nested []int
			for _, i := range active {
				m, r := &metadata[i], &results[i]
				ok, reason := check(m)
				if reason == "dns" && !m.DstIP.IsValid() && resolved[i].IsValid() {
					m.DstIP = resolved[i]
					ok, reason = check(m)
				}
				switch {
				case kind != "SUB-RULE" && (target == "PASS" || target == "PASS-RULE") && (ok || reason != ""):
					reason = "pass"
				case reason != "":
					r.addIssue(reason, location)
				case !ok:
					reason = mismatchReason(kind)
				case kind == "SUB-RULE":
					reason = "enter"
					nested = append(nested, i)
				default:
					reason = "match"
					r.Policy, r.Group, r.Match = target, groups[target], &location
					if rematch[target] {
						r.addIssue("context", location)
					}
				}
				if batch.Trace && i == 0 {
					r.Trace = append(r.Trace, ruleTestStep{location, reason})
				}
				if reason != "match" && reason != "enter" {
					next = append(next, i)
				}
			}
			if len(nested) > 0 {
				rest, err := walk(raw.SubRules[target], target, nested, depth+1)
				if err != nil {
					return nil, err
				}
				next = append(next, rest...)
			}
			active = next
		}
		return active, nil
	}
	if _, err = walk(raw.Rule, "", pending, 0); err != nil {
		return nil, err
	}
	for i, m := range metadata {
		if m.DstIP.IsValid() {
			results[i].Address = m.DstIP.String()
		}
	}
	return json.Marshal(results)
}

// One example per cause keeps the output bounded even for very large rule sets.
func (r *ruleTestResult) addIssue(reason string, rule ruleTestLocation) {
	for _, previous := range r.Issues {
		if previous.Reason == reason {
			return
		}
	}
	r.Issues = append(r.Issues, ruleTestIssue{Reason: reason, Rule: rule})
}

func (in ruleTestInput) parse(m *C.Metadata) (string, string) {
	switch in.Network {
	case "TCP":
		m.NetWork = C.TCP
	case "UDP", "QUIC":
		m.NetWork = C.UDP
		m.QUIC = in.Network == "QUIC"
	default:
		return "", "network"
	}
	host, port := strings.TrimSpace(in.Destination), strings.TrimSpace(in.Port)
	// Bare IPv6 literals must not be split at the last colon.
	if _, err := netip.ParseAddr(host); err != nil {
		raw := host
		if !strings.Contains(raw, "://") {
			raw = "//" + raw
		}
		u, err := url.Parse(raw)
		if err != nil || u.User != nil || u.Hostname() == "" || strings.HasSuffix(u.Host, ":") {
			return "", "destination"
		}
		host = u.Hostname()
		if strings.HasPrefix(u.Host, "[") && !strings.Contains(host, ":") {
			return "", "destination"
		}
		if explicit := u.Port(); explicit != "" {
			if p, err := strconv.ParseUint(explicit, 10, 16); err != nil || p == 0 {
				return "", "port"
			}
			if port == "" {
				port = explicit
			}
		}
		if port == "" {
			switch u.Scheme {
			case "http", "ws":
				port = "80"
			case "", "https", "wss":
				port = "443"
			default:
				return "", "port"
			}
		}
	}
	if port == "" {
		port = "443"
	}
	p, err := strconv.ParseUint(port, 10, 16)
	if err != nil || p == 0 {
		return "", "port"
	}
	m.DstPort = uint16(p)
	if ip, err := netip.ParseAddr(host); err == nil && ip.Zone() == "" {
		m.DstIP = ip.Unmap()
		return m.DstIP.String(), ""
	}
	host, err = idna.Lookup.ToASCII(strings.TrimSuffix(host, "."))
	if err != nil || host == "" || len(host) > 253 || strings.Trim(host, "0123456789.") == "" {
		return "", "destination"
	}
	for label := range strings.SplitSeq(host, ".") {
		if label == "" || len(label) > 63 {
			return "", "destination"
		}
	}
	m.Host = host
	return host, ""
}

// A nonempty reason is a third truth value. In particular, NOT(unknown)
// must never turn into a match, and an AND with a false operand is false.
type ruleTestCheck func(*C.Metadata) (matched bool, reason string)

func unknownRuleTest(reason string) ruleTestCheck {
	return func(*C.Metadata) (bool, string) { return false, reason }
}

func newRuleTestCheck(kind, payload string, params []string, depth int, data *ruleTestData) ruleTestCheck {
	// Allowlist stateless core matchers, including inside logical expressions.
	switch kind {
	case "AND", "OR", "NOT":
		if depth >= 16 || len(payload) < 4 || payload[0] != '(' || payload[len(payload)-1] != ')' {
			return unknownRuleTest("unsupported")
		}
		parts := splitModuleTokens(payload[1:len(payload)-1], ',', true)
		if len(parts) == 0 || kind == "NOT" && len(parts) != 1 {
			return unknownRuleTest("unsupported")
		}
		var children []ruleTestCheck
		for _, part := range parts {
			if len(part) < 3 || part[0] != '(' || part[len(part)-1] != ')' {
				return unknownRuleTest("unsupported")
			}
			k, p, _, args := common.ParseRulePayload(part[1:len(part)-1], false)
			children = append(children, newRuleTestCheck(k, p, args, depth+1, data))
		}
		return func(m *C.Metadata) (bool, string) {
			var unresolved string
			for _, check := range children {
				ok, reason := check(m)
				if reason != "" {
					if unresolved == "" || reason == "dns" {
						unresolved = reason
					}
				} else if kind == "NOT" {
					return !ok, ""
				} else if ok == (kind == "OR") {
					return ok, ""
				}
			}
			return unresolved == "" && kind == "AND", unresolved
		}
	case "DOMAIN-REGEX", "PROCESS-NAME-REGEX", "PROCESS-PATH-REGEX":
		// Same engine and flags as mihomo, with a timeout for offline batches.
		expr, err := regexp2.Compile(payload, regexp2.IgnoreCase)
		if err != nil || payload == "" {
			return unknownRuleTest("unsupported")
		}
		expr.MatchTimeout = 250 * time.Millisecond
		return func(m *C.Metadata) (bool, string) {
			value := strings.ToLower(m.RuleHost())
			if kind != "DOMAIN-REGEX" {
				value = m.Process
				if kind == "PROCESS-PATH-REGEX" {
					value = m.ProcessPath
				}
				if value == "" {
					return false, "process"
				}
			}
			ok, err := expr.MatchString(value)
			if err != nil {
				return false, "unsupported"
			}
			return ok, ""
		}
	case "GEOIP", "SRC-GEOIP", "IP-ASN", "SRC-IP-ASN", "GEOSITE", "RULE-SET":
		return data.check(kind, payload, params)
	case "SUB-RULE":
		return unknownRuleTest("unsupported")
	case "UID":
		// The core's UID constructor is OS-gated. Simulate the supplied UID
		// without querying the current process or installing a platform rule.
		allowed, err := utils.NewUnsignedRanges[uint32](payload)
		if err != nil || len(allowed) == 0 {
			return unknownRuleTest("unsupported")
		}
		return func(m *C.Metadata) (bool, string) {
			if m.Uid == 0 {
				return false, "process"
			}
			return allowed.Check(m.Uid), ""
		}
	}
	rule, err := rules.ParseRule(kind, payload, "", params, nil)
	if err != nil {
		return unknownRuleTest("unsupported")
	}
	src, noResolve := common.ParseParams(params)
	return func(m *C.Metadata) (bool, string) {
		switch kind {
		case "IP-CIDR", "IP-CIDR6", "IP-SUFFIX", "SRC-IP-CIDR", "SRC-IP-SUFFIX":
			if src || strings.HasPrefix(kind, "SRC-") {
				if !m.SrcIP.IsValid() {
					return false, "context"
				}
			} else if !m.DstIP.IsValid() {
				if noResolve {
					return false, "address"
				}
				return false, "dns"
			}
		case "PROCESS-NAME", "PROCESS-NAME-WILDCARD":
			if m.Process == "" {
				return false, "process"
			}
		case "PROCESS-PATH", "PROCESS-PATH-WILDCARD":
			if m.ProcessPath == "" {
				return false, "process"
			}
		case "SRC-PORT", "IN-PORT", "IN-TYPE", "IN-NAME", "IN-USER", "REMATCH-NAME", "DSCP":
			if kind == "SRC-PORT" && m.SrcPort == 0 || kind == "IN-PORT" && m.InPort == 0 ||
				kind == "IN-TYPE" && m.Type < 0 || kind == "IN-NAME" && m.InName == "" ||
				kind == "IN-USER" && m.InUser == "" || kind == "REMATCH-NAME" && m.RematchName == "" ||
				kind == "DSCP" && m.DSCP > 63 {
				return false, "context"
			}
		}
		ok, _ := rule.Match(m, C.RuleMatchHelper{})
		return ok, ""
	}
}

func (in simulationCase) applyMetadata(m *C.Metadata) bool {
	v := func(key string) string { return strings.TrimSpace(in.Metadata[key]) }
	m.Type = -1
	m.DSCP = 255
	for key, addr := range map[string]*netip.Addr{"sourceIP": &m.SrcIP, "destinationIP": &m.DstIP, "inboundIP": &m.InIP} {
		if value := v(key); value != "" {
			ip, err := netip.ParseAddr(value)
			if err != nil || ip.Zone() != "" || addr.IsValid() && ip.Unmap() != *addr {
				return false
			}
			*addr = ip.Unmap()
		}
	}
	for key, port := range map[string]*uint16{"sourcePort": &m.SrcPort, "inboundPort": &m.InPort} {
		if value := v(key); value != "" {
			number, err := strconv.ParseUint(value, 10, 16)
			if err != nil || number == 0 {
				return false
			}
			*port = uint16(number)
		}
	}
	if value := v("inboundType"); value != "" {
		t, err := C.ParseType(strings.ToUpper(value))
		if err != nil {
			return false
		}
		m.Type = *t
	}
	if value := v("uid"); value != "" {
		number, err := strconv.ParseUint(value, 10, 32)
		if err != nil || number == 0 {
			return false
		}
		m.Uid = uint32(number)
	}
	if value := v("dscp"); value != "" {
		number, err := strconv.ParseUint(value, 10, 6)
		if err != nil {
			return false
		}
		m.DSCP = uint8(number)
	}
	m.InName, m.InUser, m.RematchName = v("inboundName"), v("inboundUser"), v("rematchName")
	m.Process, m.ProcessPath = v("process"), v("processPath")
	if m.Process == "" && m.ProcessPath != "" {
		m.Process = path.Base(strings.ReplaceAll(m.ProcessPath, "\\", "/"))
	}
	if host := v("sniffHost"); host != "" {
		var sniff C.Metadata
		if _, reason := (ruleTestInput{Destination: host, Network: "TCP"}).parse(&sniff); reason != "" || sniff.Host == "" || strings.ContainsAny(host, ":/?#@") {
			return false
		}
		m.SniffHost = sniff.Host
	}
	return true
}

func mismatchReason(kind string) string {
	switch {
	case strings.HasPrefix(kind, "DOMAIN"), kind == "GEOSITE":
		return "domainMismatch"
	case strings.HasSuffix(kind, "PORT"):
		return "portMismatch"
	case kind == "NETWORK":
		return "networkMismatch"
	case kind == "RULE-SET":
		return "outsideSet"
	case strings.HasPrefix(kind, "PROCESS-"), kind == "UID":
		return "processMismatch"
	case strings.Contains(kind, "IP"):
		return "ipMismatch"
	case kind == "AND", kind == "NOT", kind == "OR", kind == "SUB-RULE":
		return "logicMismatch"
	default:
		return "contextMismatch"
	}
}
