package libmihomo

import (
	"bytes"
	"encoding/json"
	"errors"
	"net/netip"
	"net/url"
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
	Position int    `json:"position"` // One-based within the profile or the combined module rules.
	Module   bool   `json:"module"`
	Text     string `json:"text"`
}

type ruleTestIssue struct {
	Reason string           `json:"reason"`
	Rule   ruleTestLocation `json:"rule"`
}

type ruleTestResult struct {
	Error  string            `json:"error,omitempty"`
	Host   string            `json:"host"`
	Port   uint16            `json:"port"`
	Mode   string            `json:"mode"`
	Policy string            `json:"policy"`
	Group  bool              `json:"group"`
	Match  *ruleTestLocation `json:"match,omitempty"`
	Issues []ruleTestIssue   `json:"issues"`
}

// RunRuleTests evaluates a batch against a private profile snapshot. Never call
// ParseRawConfig or tunnel.Match here: they can initialize providers, download
// GEO data, touch rule counters or change a group's selection.
func RunRuleTests(profile string, modulesJSON, casesJSON []byte) ([]byte, error) {
	var inputs []ruleTestInput
	if err := json.Unmarshal(casesJSON, &inputs); err != nil || len(inputs) == 0 {
		return nil, errors.New("invalid rule test cases")
	}
	raw, err := decodeMobileProfile([]byte(profile))
	if err != nil {
		return nil, err
	}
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
	for i, input := range inputs {
		r := &results[i]
		r.Mode, r.Issues = raw.Mode.String(), []ruleTestIssue{}
		r.Host, r.Error = input.parse(&metadata[i])
		if r.Error != "" {
			continue
		}
		r.Port = metadata[i].DstPort
		if r.Mode != "rule" {
			r.Policy = strings.ToUpper(r.Mode)
			r.Group = groups[r.Policy]
			continue
		}
		if metadata[i].Host != "" {
			if host := hosts.Search(metadata[i].Host); host != nil {
				metadata[i].DstIP = host.Data()
			}
		}
		r.Policy = "DIRECT" // mihomo's fallback when no rule matches.
		pending = append(pending, i)
	}
	for index, line := range raw.Rule {
		if len(pending) == 0 {
			break
		}
		kind, payload, target, params := common.ParseRulePayload(line, true)
		if target == "" {
			return nil, errors.New("missing rule target")
		}
		if target == "PASS" && kind != "SUB-RULE" {
			continue
		}
		location := ruleTestLocation{Position: index + 1, Module: index < moduleCount, Text: line}
		if !location.Module {
			location.Position -= moduleCount
		}
		check := newRuleTestCheck(kind, payload, params, 0)
		remaining := pending[:0]
		for _, i := range pending {
			ok, reason := check(&metadata[i])
			r := &results[i]
			if ok {
				r.Policy, r.Group, r.Match = target, groups[target], &location
				if rematch[target] {
					r.addIssue("context", location)
				}
				continue
			}
			if reason != "" {
				r.addIssue(reason, location)
			}
			remaining = append(remaining, i)
		}
		pending = remaining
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
	case "UDP":
		m.NetWork = C.UDP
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

func newRuleTestCheck(kind, payload string, params []string, depth int) ruleTestCheck {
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
			children = append(children, newRuleTestCheck(k, p, args, depth+1))
		}
		return func(m *C.Metadata) (bool, string) {
			var unresolved string
			for _, check := range children {
				ok, reason := check(m)
				if reason != "" {
					if unresolved == "" {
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
	case "DOMAIN-REGEX":
		// Same engine and flags as mihomo, with a timeout for offline batches.
		expr, err := regexp2.Compile(payload, regexp2.IgnoreCase)
		if err != nil || payload == "" {
			return unknownRuleTest("unsupported")
		}
		expr.MatchTimeout = 250 * time.Millisecond
		return func(m *C.Metadata) (bool, string) {
			ok, err := expr.MatchString(strings.ToLower(m.RuleHost()))
			if err != nil {
				return false, "unsupported"
			}
			return ok, ""
		}
	case "IP-CIDR", "IP-CIDR6", "IP-SUFFIX", "GEOIP", "IP-ASN":
		src, noResolve := common.ParseParams(params)
		if src {
			return unknownRuleTest("context")
		}
		if kind == "IP-ASN" || kind == "GEOIP" && !strings.EqualFold(payload, "lan") {
			return unknownRuleTest("geo")
		}
		rule, err := rules.ParseRule(kind, payload, "", params, nil)
		if err != nil {
			return unknownRuleTest("unsupported")
		}
		return func(m *C.Metadata) (bool, string) {
			if !m.DstIP.IsValid() {
				if noResolve {
					return false, "address"
				}
				return false, "dns"
			}
			ok, _ := rule.Match(m, C.RuleMatchHelper{})
			return ok, ""
		}
	case "GEOSITE":
		return func(m *C.Metadata) (bool, string) {
			if m.RuleHost() == "" {
				return false, ""
			}
			return false, "geo"
		}
	case "RULE-SET":
		return unknownRuleTest("provider")
	case "UID", "PROCESS-NAME", "PROCESS-PATH", "PROCESS-NAME-REGEX", "PROCESS-PATH-REGEX", "PROCESS-NAME-WILDCARD", "PROCESS-PATH-WILDCARD":
		return unknownRuleTest("process")
	case "NETWORK":
		if strings.EqualFold(payload, "QUIC") {
			return func(m *C.Metadata) (bool, string) {
				if m.NetWork == C.UDP {
					return false, "context"
				}
				return false, ""
			}
		}
	case "DOMAIN", "DOMAIN-SUFFIX", "DOMAIN-KEYWORD", "DOMAIN-WILDCARD", "DST-PORT", "MATCH":
	case "SRC-IP-CIDR", "SRC-IP-SUFFIX", "SRC-GEOIP", "SRC-IP-ASN", "SRC-PORT", "IN-PORT", "IN-NAME", "IN-USER", "IN-TYPE", "REMATCH-NAME", "DSCP":
		return unknownRuleTest("context")
	default:
		return unknownRuleTest("unsupported")
	}
	rule, err := rules.ParseRule(kind, payload, "", params, nil)
	if err != nil {
		return unknownRuleTest("unsupported")
	}
	return func(m *C.Metadata) (bool, string) {
		ok, _ := rule.Match(m, C.RuleMatchHelper{})
		return ok, ""
	}
}
