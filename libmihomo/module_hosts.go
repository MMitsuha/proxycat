package libmihomo

import (
	"net/netip"
	"regexp"
	"strconv"
	"strings"
)

// Bare IPv6 literals always use the default port; only [IPv6]:port
// is unambiguous about a nonstandard port.
func splitModuleHost(host string, standard uint16) (string, uint16, bool) {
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
