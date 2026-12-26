package libmihomo

import (
	"net/netip"
	"regexp"
	"strconv"
	"strings"

	"golang.org/x/net/publicsuffix"
)

func routeChildren(value string) [][]string {
	if len(value) < 4 || value[0] != '(' || value[len(value)-1] != ')' {
		return nil
	}
	parts := splitModuleTokens(value[1:len(value)-1], ',', true)
	if len(parts) > 128 {
		return nil
	}
	var children [][]string
	for _, part := range parts {
		if len(part) < 3 || part[0] != '(' || part[len(part)-1] != ')' {
			return nil
		}
		fields := splitModuleTokens(part[1:len(part)-1], ',', true)
		if len(fields) < 2 || len(fields) > 4 {
			return nil
		}
		fields[0] = strings.ToUpper(fields[0])
		fields[1] = unquoteModule(fields[1])
		children = append(children, fields)
	}
	return children
}

var routeKeyword = regexp.MustCompile(`^[a-z0-9_.-]{1,253}$`)
var routeWildcardLabel = regexp.MustCompile(`^[a-z0-9*-]{1,63}$`)
var extendedRouteFlag = regexp.MustCompile(`(?i),\s*extended-matching\s*(?:[,)]|$)`)
var agentWildcards = strings.NewReplacer(`\*`, ".*", `\?`, ".")

// A side condition such as DST-PORT may narrow an AND but cannot grant
// scope on its own. Every OR branch needs a bound; NOT never adds one.
// Rebuild the expression from validated leaves before mihomo parses it.
func moduleSelector(kind, value string, noResolve bool, depth int, budget *int) (string, bool) {
	if depth > 8 || *budget <= 0 || len(value) > 32<<10 {
		return "", false
	}
	*budget--
	switch kind {
	case "AND", "OR", "NOT":
		// Testing just the routed host narrows a positive extended match,
		// but would broaden a negated one. Skip that entire selector.
		if kind == "NOT" && extendedRouteFlag.MatchString(value) {
			return "", false
		}
		children := routeChildren(value)
		if kind == "NOT" && len(children) != 1 || kind != "NOT" && len(children) < 2 {
			return "", false
		}
		var items []string
		bounded := kind == "OR"
		for _, child := range children {
			childNoResolve := noResolve
			for _, flag := range child[2:] {
				switch strings.ToLower(flag) {
				case "no-resolve":
					childNoResolve = true
				case "extended-matching":
					if !strings.HasPrefix(child[0], "DOMAIN") {
						return "", false
					}
				default:
					return "", false
				}
			}
			selector, scope := moduleSelector(child[0], child[1], childNoResolve, depth+1, budget)
			if selector == "" {
				return "", false
			}
			switch kind {
			case "AND":
				bounded = bounded || scope
			case "OR":
				bounded = bounded && scope
			}
			items = append(items, "("+selector+")")
		}
		return kind + ",(" + strings.Join(items, ",") + ")", bounded
	case "DOMAIN", "DOMAIN-SUFFIX", "HOST", "HOST-SUFFIX":
		if name, ok := moduleRouteName(value); ok {
			return strings.Replace(kind, "HOST", "DOMAIN", 1) + "," + name, true
		}
	case "DOMAIN-WILDCARD", "HOST-WILDCARD":
		name := strings.ToLower(value)
		if exact, ok := moduleRouteName(name); ok {
			return "DOMAIN," + exact, true
		}
		first, suffix, hasDot := strings.Cut(name, ".")
		if hasDot && len(name) <= 253 && routeWildcardLabel.MatchString(first) && strings.Contains(first, "*") && strings.Count(first, "*") <= 2 && !strings.Contains(first, "**") {
			if _, ok := moduleRouteName(suffix); ok {
				return "DOMAIN-WILDCARD," + name, true
			}
		}
	case "DOMAIN-KEYWORD", "HOST-KEYWORD":
		key := strings.ToLower(value)
		if routeKeyword.MatchString(key) && strings.Trim(key, "-_.") != "" {
			suffix, icann := publicsuffix.PublicSuffix(key)
			return "DOMAIN-KEYWORD," + key, len(strings.Trim(key, "-_.")) >= 5 && !(icann && suffix == key)
		}
	case "DOMAIN-REGEX":
		if value == "." {
			return "DOMAIN-REGEX,.", false
		}
	case "IP-CIDR", "IP-CIDR6", "IP6-CIDR":
		prefix, err := netip.ParsePrefix(value)
		if err != nil || prefix.Addr().Is4In6() || prefix.Addr().Is4() != (kind == "IP-CIDR") ||
			prefix.Addr().Is4() && prefix.Bits() < 24 || prefix.Addr().Is6() && prefix.Bits() < 48 {
			return "", false
		}
		if kind == "IP6-CIDR" {
			kind = "IP-CIDR6"
		}
		result := kind + "," + prefix.Masked().String()
		if noResolve {
			result += ",no-resolve"
		}
		return result, true
	case "DST-PORT", "DEST-PORT":
		if port, ok := parseNonZeroPort(value); ok {
			return "DST-PORT," + strconv.Itoa(int(port)), false
		}
	case "NETWORK", "PROTOCOL":
		switch proto := strings.ToUpper(value); proto {
		case "TCP", "UDP", "QUIC":
			return "NETWORK," + proto, false
		}
	}
	return "", false
}

// HTTP-only conditions stay together on the same rewrite. They do not
// authorize routing or add any hosts to the module's MITM scope.
func (m *moduleImporter) httpRoute(kind, value, target string) {
	action := strings.ToLower(target)
	if action != "reject" && action != "reject-drop" && action != "reject-no-drop" {
		m.warn("unsupported URL-REGEX action")
		return
	}
	entry := map[string]any{"action": action}
	if kind == "AND" {
		parts := routeChildren(value)
		if len(parts) != 2 || len(parts[0]) != 2 || len(parts[1]) != 2 {
			m.warn("unsupported HTTP routing condition")
			return
		}
		if parts[0][0] == "USER-AGENT" {
			parts[0], parts[1] = parts[1], parts[0]
		}
		if parts[0][0] != "URL-REGEX" || parts[1][0] != "USER-AGENT" || parts[1][1] == "" {
			m.warn("unsupported HTTP routing condition")
			return
		}
		value = parts[0][1]
		agent := agentWildcards.Replace(regexp.QuoteMeta(parts[1][1]))
		entry["request-headers"] = map[string]string{"User-Agent": "(?i)^" + agent + "$"}
	}
	if value == "" {
		m.warn("missing URL-REGEX pattern")
		return
	}
	entry["url"] = value
	m.tls.Rules = append(m.tls.Rules, entry)
}
