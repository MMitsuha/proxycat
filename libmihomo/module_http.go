package libmihomo

import (
	"regexp"
	"strconv"
	"strings"
)

// Only literal, escaped host labels followed by a mandatory path separator
// can supply a missing plaintext host. Never infer a decryption target.
var literalHTTPPattern = regexp.MustCompile(`^\^http://([a-zA-Z0-9-]+(?:\\\.[a-zA-Z0-9-]+)+)(?::([1-9][0-9]{0,4}))?/(?:[^?*+{]|$)`)

func literalHTTPHost(pattern string) (string, bool) {
	if len(pattern) > 8192 || strings.Contains(pattern, "|") {
		return "", false
	}
	match := literalHTTPPattern.FindStringSubmatch(strings.ReplaceAll(pattern, `\/`, "/"))
	if match == nil {
		return "", false
	}
	host, ok := moduleRouteName(strings.ReplaceAll(match[1], `\.`, "."))
	if !ok {
		return "", false
	}
	if match[2] != "" {
		port, err := strconv.ParseUint(match[2], 10, 16)
		if err != nil || port == 443 {
			return "", false
		}
		host += ":" + match[2]
	}
	return host, true
}

func (m *moduleImporter) inferPlainHTTP() {
	if m.declaredHosts || len(m.tls.Domain)+len(m.http.Domain) > 0 || len(m.pendingHTTP)+len(m.tls.Rules) > 256 {
		return
	}
	patterns := m.pendingHTTP
	for _, rule := range m.tls.Rules {
		pattern, _ := rule["url"].(string)
		patterns = append(patterns, pattern)
	}
	// Decide the entire list before adding any hosts: a mixed HTTP/HTTPS
	// or indeterminate module still needs its own explicit declaration.
	hosts := make([]string, 0, len(patterns))
	for _, pattern := range patterns {
		host, ok := literalHTTPHost(pattern)
		if !ok {
			return
		}
		hosts = append(hosts, host)
	}
	if len(hosts) > 0 {
		m.hosts(strings.Join(hosts, ","), true)
	}
}
