package libmihomo

import (
	"errors"
	"net/netip"
	"net/url"
	"slices"
	"strings"
	"unicode/utf8"

	"github.com/metacubex/mihomo/config"
	"golang.org/x/net/publicsuffix"
)

const (
	maxModuleRouteRules = 4096
	maxModuleRouteHosts = 512
)

// Only normalized, explicitly permitted entries reach the runtime profile.
// Keep the presence bit separate so a denied module can still be previewed.
type moduleRoutes struct {
	present bool
	rules   []string
	hosts   map[string]string
}

func (r moduleRoutes) hasPolicy() bool { return r.present }

func (r *moduleRoutes) append(other moduleRoutes) error {
	if len(r.rules)+len(other.rules) > maxModuleRouteRules || len(r.hosts)+len(other.hosts) > maxModuleRouteHosts {
		return errors.New("too many module routing rules or hosts")
	}
	r.present = r.present || other.present
	r.rules = append(r.rules, other.rules...)
	if len(other.hosts) != 0 && r.hosts == nil {
		r.hosts = make(map[string]string)
	}
	for name, target := range other.hosts {
		if _, exists := r.hosts[name]; !exists {
			r.hosts[name] = target
		}
	}
	return nil
}

func (r moduleRoutes) apply(raw *config.RawConfig) {
	if len(r.rules) > 0 {
		raw.Rule = slices.Concat(r.rules, raw.Rule)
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
	ip, err := netip.ParseAddr(unquoteModule(value))
	if !valid || err != nil || ip.Zone() != "" {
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

func (m *moduleImporter) routeRule(line string) {
	// URL-REGEX is evaluated against decrypted HTTP, never by the routing
	// engine. The module must still supply a positive HTTP or MITM scope.
	if kind, rest, found := strings.Cut(line, ","); found && strings.EqualFold(strings.TrimSpace(kind), "URL-REGEX") {
		last := strings.LastIndexByte(rest, ',')
		if last > 0 {
			action := strings.ToLower(strings.TrimSpace(rest[last+1:]))
			pattern := unquoteModule(rest[:last])
			if pattern != "" && (action == "reject" || action == "reject-drop" || action == "reject-no-drop") {
				m.tls.Rules = append(m.tls.Rules, map[string]any{"action": action, "url": pattern})
				return
			}
		}
		m.warn("unsupported URL-REGEX action")
		return
	}
	parts := strings.SplitN(line, ",", 5)
	if len(parts) < 3 || len(parts) > 4 || len(parts) == 4 && !strings.EqualFold(strings.TrimSpace(parts[3]), "no-resolve") {
		m.warn("unsupported routing rule or option")
		return
	}
	kind := strings.ToUpper(strings.TrimSpace(parts[0]))
	target := strings.ToUpper(strings.TrimSpace(parts[2]))
	switch target {
	case "DIRECT", "REJECT", "REJECT-DROP":
	default:
		m.warn("unsupported routing policy")
		return
	}
	value := unquoteModule(parts[1])
	if kind == "RULE-SET" || kind == "DOMAIN-SET" {
		ref, err := url.Parse(value)
		if err != nil || ref.Scheme != "https" || ref.Hostname() == "" || ref.User != nil {
			m.warn("rule sets require an HTTPS URL")
			return
		}
		if m.policyAllowed() {
			m.routeSet(kind, value, target, len(parts) == 4)
		}
		return
	}
	m.routeEntry(kind, value, target, len(parts) == 4)
}

func (m *moduleImporter) routeEntry(kind, value, target string, noResolve bool) {
	switch kind {
	case "DOMAIN", "DOMAIN-SUFFIX", "HOST", "HOST-SUFFIX":
		name, ok := moduleRouteName(value)
		if !ok {
			m.warn("invalid routing domain")
			return
		}
		kind = strings.Replace(kind, "HOST", "DOMAIN", 1)
		value = name
	case "IP-CIDR", "IP-CIDR6", "IP6-CIDR":
		prefix, err := netip.ParsePrefix(value)
		if err != nil || prefix.Addr().Is4In6() || prefix.Addr().Is4() != (kind == "IP-CIDR") ||
			prefix.Addr().Is4() && prefix.Bits() < 24 || prefix.Addr().Is6() && prefix.Bits() < 48 {
			m.warn("invalid or overly broad routing network")
			return
		}
		if kind == "IP6-CIDR" {
			kind = "IP-CIDR6"
		}
		value = prefix.Masked().String()
		if noResolve {
			target += ",no-resolve"
		}
	default:
		m.warn("unsupported routing rule")
		return
	}
	if !m.policyAllowed() {
		return
	}
	if len(m.out.Routes.rules) >= maxModuleRouteRules {
		m.err = errors.New("too many module routing rules")
		return
	}
	m.out.Routes.rules = append(m.out.Routes.rules, kind+","+value+","+target)
}

// A downloaded set supplies selectors only, never policies or further URLs.
func (m *moduleImporter) routeSet(kind, address, target string, noResolve bool) {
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
				m.routeEntry("DOMAIN-SUFFIX", suffix, target, false)
			} else {
				m.routeEntry("DOMAIN", line, target, false)
			}
			continue
		}
		fields := strings.SplitN(line, ",", 3)
		if len(fields) < 2 || len(fields) == 3 && !strings.EqualFold(strings.TrimSpace(fields[2]), "no-resolve") {
			m.warn("unsupported rule set entry")
			continue
		}
		m.routeEntry(strings.ToUpper(strings.TrimSpace(fields[0])), strings.TrimSpace(fields[1]), target, noResolve || len(fields) == 3)
	}
}
