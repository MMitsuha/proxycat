package libmihomo

import (
	"errors"
	"net/netip"
	"net/url"
	"slices"
	"strings"
	"unicode/utf8"

	"github.com/metacubex/mihomo/config"
	"github.com/metacubex/mihomo/rules/common"
	"golang.org/x/net/publicsuffix"
)

const (
	maxModuleRouteRules = 4096
	maxModuleRouteHosts = 512
)

// Only normalized, explicitly permitted entries reach the runtime profile.
// Keep the presence bit separate so a denied module can still be previewed.
type moduleRoutes struct {
	present                         bool
	rules                           []string
	pre                             []string
	noTrack, namedTargets, extended bool
	hosts                           map[string]string
}

func (r moduleRoutes) hasPolicy() bool { return r.present }

var errModuleRouteLimit = errors.New("too many module routing rules or hosts")

// IsModuleRouteLimitError identifies an aggregate catalog limit rejection.
func IsModuleRouteLimitError(err error) bool { return errors.Is(err, errModuleRouteLimit) }

func (r *moduleRoutes) append(other moduleRoutes) error {
	if len(r.rules)+len(r.pre)+len(other.rules)+len(other.pre) > maxModuleRouteRules {
		return errModuleRouteLimit
	}
	r.present = r.present || other.present
	r.namedTargets = r.namedTargets || other.namedTargets
	r.pre = append(r.pre, other.pre...)
	r.rules = append(r.rules, other.rules...)
	if len(other.hosts) != 0 && r.hosts == nil {
		r.hosts = make(map[string]string)
	}
	for name, target := range other.hosts {
		if _, exists := r.hosts[name]; !exists {
			// Duplicate names retain their first definition and consume one slot.
			if len(r.hosts) >= maxModuleRouteHosts {
				return errModuleRouteLimit
			}
			r.hosts[name] = target
		}
	}
	return nil
}

func (r moduleRoutes) apply(raw *config.RawConfig) {
	if len(r.rules)+len(r.pre) > 0 {
		rules := slices.Concat(r.pre, r.rules)
		if r.namedTargets {
			// Recheck on every profile switch. Never fall back to DIRECT.
			available := map[string]bool{"DIRECT": true, "REJECT": true, "REJECT-DROP": true}
			for _, list := range [][]map[string]any{raw.ProxyGroup, raw.Proxy} {
				for _, v := range list {
					if name, ok := v["name"].(string); ok && name != "" {
						available[name] = true
					}
				}
			}
			rules = slices.DeleteFunc(rules, func(line string) bool {
				_, _, target, _ := common.ParseRulePayload(line, true)
				return !available[target]
			})
		}
		raw.Rule = slices.Concat(rules, raw.Rule)
	}
	if len(r.hosts) == 0 {
		return
	}
	// Prefer the user's explicit profile hosts over module defaults.
	if raw.Hosts == nil {
		raw.Hosts = make(map[string]any)
	}
	existing := make(map[string]bool, len(raw.Hosts))
	for name := range raw.Hosts {
		existing[strings.TrimSuffix(strings.ToLower(name), ".")] = true
	}
	for name, target := range r.hosts {
		if !existing[name] {
			raw.Hosts[name] = target
		}
	}
}

func (m *moduleImporter) policyAllowed() bool {
	if !m.out.Routes.present && !m.input.AllowPolicy {
		m.warn("routing rules and host overrides require permission")
	}
	m.out.Routes.present = true
	return m.input.AllowPolicy
}

func moduleRouteName(value string) (string, bool) {
	name := strings.ToLower(strings.TrimSuffix(unquoteModule(value), "."))
	if len(name) > 253 || strings.ContainsAny(name, "*+_") || !externalHost.MatchString(name) {
		return "", false
	}
	if _, err := netip.ParseAddr(name); err == nil {
		return "", false
	}
	for label := range strings.SplitSeq(name, ".") {
		if len(label) > 63 || strings.HasPrefix(label, "-") || strings.HasSuffix(label, "-") {
			return "", false
		}
	}
	_, err := publicsuffix.EffectiveTLDPlusOne(name)
	return name, err == nil
}

func (m *moduleImporter) routeHost(name, value string) {
	domain, valid := moduleRouteName(name)
	ip, ok := parsePlainIP(unquoteModule(value))
	if !valid || !ok {
		m.warn("a host override requires an exact domain and one IP address")
		return
	}
	if !m.policyAllowed() {
		return
	}
	hosts := m.out.Routes.hosts
	if hosts == nil {
		hosts = make(map[string]string)
		m.out.Routes.hosts = hosts
	}
	if _, exists := hosts[domain]; exists {
		m.warn("duplicate host override")
		return
	}
	if len(hosts) >= maxModuleRouteHosts {
		m.err = errors.New("too many module host overrides")
		return
	}
	hosts[domain] = ip.String()
}

type routeOptions struct {
	noResolve, pre, noTrack bool
}

func (m *moduleImporter) routeRule(line, template string) {
	parts := splitModuleTokens(line, ',', true)
	if m.out.Format == "Loon" {
		if len(parts) == 2 {
			parts = append(parts, "PROXY")
		} else if len(parts) == 3 && strings.EqualFold(parts[2], "no-resolve") {
			parts = []string{parts[0], parts[1], "PROXY", parts[2]}
		}
	}
	if len(parts) < 3 {
		m.warn("incomplete routing rule")
		return
	}
	var opts routeOptions
	for len(parts) > 3 {
		switch strings.ToLower(parts[len(parts)-1]) {
		case "no-resolve":
			opts.noResolve = true
		case "pre-matching":
			opts.pre = true
		case "no-track":
			opts.noTrack = true
		case "extended-matching":
			if !strings.HasPrefix(strings.ToUpper(parts[0]), "DOMAIN") && !strings.EqualFold(parts[0], "RULE-SET") && !strings.EqualFold(parts[0], "URL-REGEX") {
				m.warn("unsupported extended-matching selector")
				return
			}
		default:
			// A bare URL regex may contain unescaped commas.
			if strings.EqualFold(parts[0], "URL-REGEX") {
				parts = []string{parts[0], strings.Join(parts[1:len(parts)-1], ","), parts[len(parts)-1]}
				continue
			}
			m.warn("unsupported routing option")
			return
		}
		parts = parts[:len(parts)-1]
	}
	kind, value, target := strings.ToUpper(parts[0]), unquoteModule(parts[1]), strings.ToUpper(parts[2])
	http := kind == "URL-REGEX" || kind == "AND" && strings.Contains(strings.ToUpper(value), "URL-REGEX,")
	if (m.input.AllowPolicy || http) && !m.out.Routes.extended && extendedRouteFlag.MatchString(line) {
		m.out.Routes.extended = true
		m.warn("extended-matching uses the current host only")
	}
	if opts.noTrack && !m.out.Routes.noTrack && (m.input.AllowPolicy || http) {
		m.out.Routes.noTrack = true
		m.warn("no-track does not change local connection logging")
	}
	if http {
		m.httpRoute(kind, value, target)
		return
	}
	switch target {
	case "DIRECT", "REJECT", "REJECT-DROP", "PROXY":
	case "REJECT-NO-DROP":
		target = "REJECT"
		if m.input.AllowPolicy {
			m.warn("routing policy REJECT-NO-DROP mapped to REJECT")
		}
	default:
		// Only an explicit choice in the parameters page may supply a
		// custom exit. A module's own default is not user authorization.
		fields := splitModuleTokens(template, ',', true)
		if len(fields) < 3 || !m.chosenRouteTarget(fields[2], parts[2]) {
			m.warn("unsupported routing policy")
			return
		}
		target = parts[2]
	}
	if kind == "RULE-SET" || kind == "DOMAIN-SET" {
		ref, err := url.Parse(value)
		if err != nil || !isValidHTTPSURL(ref) {
			m.warn("rule sets require an HTTPS URL")
			return
		}
		if m.policyAllowed() {
			m.routeSet(kind, value, target, opts)
		}
		return
	}
	m.routeEntry(kind, value, target, opts)
}

func (m *moduleImporter) chosenRouteTarget(token, target string) bool {
	if target == "" || len(target) > 256 || strings.ContainsAny(target, ",\r\n\x00") {
		return false
	}
	if !strings.HasPrefix(token, "${args.") && !strings.HasPrefix(token, "{{{") && !(m.out.Format == "Loon" && strings.HasPrefix(token, "{")) {
		return false
	}
	key := strings.TrimPrefix(strings.TrimSpace(strings.Trim(strings.TrimPrefix(token, "$"), "{}")), "args.")
	return m.input.Values[key] == target && m.values[key] == target
}

func (m *moduleImporter) routeEntry(kind, value, target string, opts routeOptions) {
	budget := 128
	selector, bounded := moduleSelector(kind, value, opts.noResolve, 0, &budget)
	if selector == "" || !bounded {
		m.warn("unsupported or overly broad routing selector")
		return
	}
	if !m.policyAllowed() {
		return
	}
	r := &m.out.Routes
	if len(r.rules)+len(r.pre) >= maxModuleRouteRules {
		m.err = errors.New("too many module routing rules")
		return
	}
	if target != "DIRECT" && target != "REJECT" && target != "REJECT-DROP" && !r.namedTargets {
		r.namedTargets = true
		m.warn("named routing targets require an exact proxy or group name in the active profile")
	}
	// mihomo puts no-resolve after the top-level target, but inside
	// each CIDR leaf of a logical expression.
	if before, found := strings.CutSuffix(selector, ",no-resolve"); found {
		selector, target = before, target+",no-resolve"
	}
	dst := &r.rules
	if opts.pre {
		dst = &r.pre
	}
	*dst = append(*dst, selector+","+target)
}

// A downloaded set supplies selectors only, never policies or further URLs.
func (m *moduleImporter) routeSet(kind, address, target string, opts routeOptions) {
	data, ready := m.cachedModuleFile(address)
	if !ready {
		return
	}
	if !utf8.Valid(data) {
		m.warn("rule set is not UTF-8 text")
		return
	}
	for raw := range strings.SplitSeq(strings.TrimPrefix(string(data), "\uFEFF"), "\n") {
		if m.err != nil {
			return
		}
		line := withoutModuleComment(strings.TrimSpace(raw))
		if line == "" {
			continue
		}
		if kind == "DOMAIN-SET" {
			if suffix, found := strings.CutPrefix(line, "."); found {
				m.routeEntry("DOMAIN-SUFFIX", suffix, target, opts)
			} else {
				m.routeEntry("DOMAIN", line, target, opts)
			}
			continue
		}
		fields := splitModuleTokens(line, ',', true)
		if len(fields) < 2 || len(fields) > 3 || len(fields) == 3 && !strings.EqualFold(fields[2], "no-resolve") {
			m.warn("unsupported rule set entry")
			continue
		}
		entry := opts
		entry.noResolve = opts.noResolve || len(fields) == 3
		m.routeEntry(strings.ToUpper(fields[0]), unquoteModule(fields[1]), target, entry)
	}
}
