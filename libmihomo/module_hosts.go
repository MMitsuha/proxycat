package libmihomo

import (
	"net/netip"
	"regexp"
	"slices"
	"strconv"
	"strings"

	"github.com/metacubex/mihomo/config"
)

// Bare IPv6 literals always use the default port; only [IPv6]:port
// is unambiguous about a nonstandard port.
func splitModuleHost(host string, standard uint16) (string, uint16, bool) {
	// Zero is reserved internally for :*. Explicit :0 stays invalid.
	if name, ok := strings.CutSuffix(host, ":*"); ok {
		if strings.Contains(name, ":") {
			if !strings.HasPrefix(name, "[") || !strings.HasSuffix(name, "]") {
				return "", 0, false
			}
			ip, err := netip.ParseAddr(name[1 : len(name)-1])
			if err != nil || !ip.Is6() || ip.Zone() != "" {
				return "", 0, false
			}
			name = ip.String()
		}
		return name, 0, true
	}
	if strings.Count(host, ":") > 1 {
		if addr, err := netip.ParseAddrPort(host); err == nil {
			return addr.Addr().String(), addr.Port(), addr.Port() != 0 && addr.Addr().Zone() == ""
		}
		if strings.HasPrefix(host, "[") && strings.HasSuffix(host, "]") {
			host = host[1 : len(host)-1]
		}
		ip, err := netip.ParseAddr(host)
		return ip.String(), standard, err == nil && ip.Zone() == ""
	}
	if name, number, hasPort := strings.Cut(host, ":"); hasPort {
		p, err := strconv.ParseUint(number, 10, 16)
		return name, uint16(p), err == nil && p != 0
	}
	return host, standard, true
}

// Each explicit port gets a single combined filter, so a header action
// never fires twice if the same name also matches a wildcard port.
func applyModulePorts(m *config.RawMitm, extras []modulePortScope) {
	if len(m.Ports) != 1 {
		return
	}
	var all modulePortScope
	var fixed []modulePortScope
	if m.Ports[0] == 0 {
		all = modulePortScope{Domains: m.Domain, Exclude: m.ExcludeDomain}
	} else {
		fixed = append(fixed, modulePortScope{Port: m.Ports[0], Domains: m.Domain, Exclude: m.ExcludeDomain})
	}
	for _, s := range extras {
		if s.Plain != m.HTTPOnly {
			continue
		}
		if s.Port == 0 {
			all.Domains = append(all.Domains, s.Domains...)
			all.Exclude = append(all.Exclude, s.Exclude...)
		} else if len(fixed) > 0 && s.Port == fixed[0].Port {
			fixed[0].Exclude = append(fixed[0].Exclude, s.Exclude...)
		} else {
			fixed = append(fixed, s)
		}
	}
	if len(all.Domains) > 0 {
		m.AllPorts, m.Ports, m.Domain, m.ExcludeDomain = true, nil, all.Domains, all.Exclude
	} else {
		m.ExcludeDomain = slices.Concat(fixed[0].Exclude, all.Exclude)
		fixed = fixed[1:]
	}
	for _, s := range fixed {
		if len(s.Domains) == 0 && !m.AllPorts {
			continue
		}
		if !m.AllPorts {
			s.Exclude = slices.Concat(s.Exclude, all.Exclude)
		}
		m.AdditionalScopes = append(m.AdditionalScopes, config.MitmPortScope{
			Port: s.Port, Domains: s.Domains, Exclude: s.Exclude,
		})
	}
}

// The wildcard may vary just one label. Require two other concrete labels
// for both partial first labels and a whole wildcard top-level suffix.
var modulePartialHost = regexp.MustCompile(`^[a-z0-9_-]*\*[a-z0-9_-]*([.][a-z0-9_][a-z0-9_-]*){2,}$`)

func validModuleHost(host string) bool {
	if len(host) > 253 {
		return false
	}
	if strings.Contains(host, ":") {
		ip, err := netip.ParseAddr(host)
		return err == nil && ip.Is6() && ip.Zone() == ""
	}
	if name, ok := strings.CutSuffix(host, ".*"); ok {
		return !strings.ContainsAny(name, "+*") && externalHost.MatchString(name)
	}
	return externalHost.MatchString(host) || modulePartialHost.MatchString(host)
}
