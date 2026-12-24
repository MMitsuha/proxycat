package libmihomo

import (
	"encoding/json"
	"io"
	"net/url"
	"regexp"
	"slices"
	"strconv"
	"strings"

	"github.com/metacubex/mihomo/adapter/outboundgroup"
	"github.com/metacubex/mihomo/common/structure"
	"github.com/metacubex/mihomo/rules"
	"github.com/metacubex/mihomo/rules/common"
	"go.yaml.in/yaml/v3"
)

// Only export locations, declaration names and known app values. Parser
// errors can quote passwords, subscription URLs or whole lines of YAML.
type doctorFinding struct {
	Code        string `json:"code"`
	Line        int    `json:"line"`
	RelatedLine int    `json:"relatedLine,omitempty"`
	Subject     string `json:"subject,omitempty"`
	Value       string `json:"value,omitempty"`
}

type profileDoctor struct {
	*mobileProfile
	root     *yaml.Node
	findings []doctorFinding
	declared map[string]bool
	used     map[string]bool
}

// DiagnoseProfile checks a snapshot of the saved YAML. Reuse the offline
// stages of Validate. Calling ParseRawConfig can download missing Geo data
// and replace invalid databases, even when the config is never applied.
func DiagnoseProfile(source string, settingsJSON []byte) ([]byte, error) {
	settings := defaultSettings()
	if len(settingsJSON) > 0 {
		if err := json.Unmarshal(settingsJSON, &settings); err != nil {
			return nil, err
		}
	}
	return json.Marshal(diagnoseProfile(source, settings))
}

func diagnoseProfile(source string, settings RuntimeSettings) []doctorFinding {
	// DefaultRawConfig reads process-wide defaults which Validate can
	// temporarily change. Release the lock before inspecting the snapshot.
	startMu.Lock()
	profile, err := decodeMobileProfile([]byte(source))
	startMu.Unlock()
	if err != nil {
		return []doctorFinding{doctorYAMLError(err)}
	}
	// Keep the source tree for line numbers. Use the core's decoded values
	// for semantics, including YAML anchors, merge keys and typed fields.
	reader := yaml.NewDecoder(strings.NewReader(source))
	var doc, extra yaml.Node
	if err := reader.Decode(&doc); err != nil {
		return []doctorFinding{doctorYAMLError(err)}
	}
	if doc.Content[0].Kind != yaml.MappingNode {
		return []doctorFinding{{Code: "invalidYAML", Line: doc.Content[0].Line}}
	}
	if err := reader.Decode(&extra); err != io.EOF {
		if err != nil {
			return []doctorFinding{doctorYAMLError(err)}
		}
		return []doctorFinding{{Code: "invalidYAML", Line: extra.Line}}
	}

	d := profileDoctor{
		mobileProfile: profile, root: doc.Content[0], findings: []doctorFinding{},
		declared: map[string]bool{"DIRECT": true, "REJECT": true, "REJECT-DROP": true, "COMPATIBLE": true, "PASS": true, "PASS-RULE": true},
		used:     map[string]bool{"GLOBAL": true},
	}
	d.checkReferences()
	d.checkOverrides(settings)
	slices.SortStableFunc(d.findings, func(a, b doctorFinding) int { return a.Line - b.Line })
	return d.findings
}

var doctorErrorLine = regexp.MustCompile(`\bline ([0-9]+):`)

func doctorYAMLError(err error) doctorFinding {
	result := doctorFinding{Code: "invalidYAML"}
	if match := doctorErrorLine.FindStringSubmatch(err.Error()); match != nil {
		result.Line, _ = strconv.Atoi(match[1])
	}
	for _, key := range []string{"tun.dns-mode", "tun.dns-hijack"} {
		if strings.HasPrefix(err.Error(), key+":") {
			result.Subject = key
		}
	}
	return result
}

func doctorItem(list *yaml.Node, i int) *yaml.Node {
	if list != nil && list.Kind == yaml.AliasNode {
		list = list.Alias
	}
	if list == nil || list.Kind != yaml.SequenceNode || i >= len(list.Content) {
		return nil
	}
	return list.Content[i]
}

func doctorLine(n *yaml.Node) int {
	if n == nil {
		return 0
	}
	return n.Line
}

func (d *profileDoctor) add(code, subject string, n *yaml.Node) {
	d.findings = append(d.findings, doctorFinding{Code: code, Subject: subject, Line: doctorLine(n)})
}

func (d *profileDoctor) reference(name string, n *yaml.Node) {
	if !d.declared[name] {
		d.add("missingTarget", name, n)
	}
	d.used[name] = true
}

func (d *profileDoctor) checkReferences() {
	// Record all names first. Groups can refer to groups defined later.
	var candidates []doctorFinding
	for _, section := range []struct {
		key, unused string
		items       []map[string]any
	}{
		{"proxies", "unusedNode", d.Proxy},
		{"proxy-groups", "unusedGroup", d.ProxyGroup},
	} {
		list := sectionValue(d.root, section.key)
		for i, entry := range section.items {
			node := doctorItem(list, i)
			name := proxyName(entry)
			if name == "" {
				d.add("invalidDefinition", section.key, node)
				continue
			}
			if d.declared[name] {
				d.add("duplicateName", name, node)
				continue
			}
			d.declared[name] = true
			if section.key == "proxies" {
				kind, _ := entry["type"].(string)
				if _, supported := proxyEditorOptions()[kind]; !supported {
					d.add("invalidDefinition", section.key, node)
					continue
				}
			}
			candidates = append(candidates, doctorFinding{Code: section.unused, Subject: name, Line: doctorLine(node)})
		}
	}
	d.declared["GLOBAL"] = true

	includeAll := false
	groups := sectionValue(d.root, "proxy-groups")
	decoder := structure.NewDecoder(structure.Option{TagName: "group", WeaklyTypedInput: true})
	for i, entry := range d.ProxyGroup {
		item := doctorItem(groups, i)
		if proxyName(entry) == "" {
			continue
		}
		var group outboundgroup.GroupCommonOption
		err := decoder.Decode(entry, &group)
		_, stringName := entry["name"].(string)
		if err != nil || !stringName || group.Type == "" || (len(group.Proxies) == 0 && len(group.Use) == 0 &&
			!group.IncludeAll && !group.IncludeAllProxies && !group.IncludeAllProviders) {
			d.add("invalidDefinition", "proxy-groups", item)
			d.used[proxyName(entry)] = true
		}
		includeAll = includeAll || group.IncludeAll || group.IncludeAllProxies
		for j, name := range group.Proxies {
			d.reference(name, doctorItem(sectionValue(item, "proxies"), j))
		}
		if !group.IncludeAll && !group.IncludeAllProviders {
			for j, name := range group.Use {
				if _, ok := d.ProxyProvider[name]; !ok {
					d.add("missingProvider", name, doctorItem(sectionValue(item, "use"), j))
				}
			}
		}
		if group.EmptyFallback != "" {
			d.reference(group.EmptyFallback, sectionValue(item, "empty-fallback"))
		}
	}
	d.checkRules(d.Rule, sectionValue(d.root, "rules"))
	for name, sub := range d.SubRules {
		d.checkRules(sub, sectionValue(sectionValue(d.root, "sub-rules"), name))
	}
	for i, tunnel := range d.Tunnels {
		if tunnel.Proxy != "" {
			d.reference(tunnel.Proxy, doctorItem(sectionValue(d.root, "tunnels"), i))
		}
	}
	d.collectIndirectReferences(d.root)
	for _, f := range candidates {
		if !d.used[f.Subject] && !(includeAll && f.Code == "unusedNode") {
			d.findings = append(d.findings, f)
		}
	}
}

// Providers, listeners and individual nodes may specify a dialer or
// proxy. DNS servers may reference a proxy in a URL fragment. Walk the
// source tree once without expanding aliases (their anchors occur here too).
func (d *profileDoctor) collectIndirectReferences(n *yaml.Node) {
	for i, child := range n.Content {
		if n.Kind == yaml.MappingNode && i%2 == 0 {
			switch strings.ToLower(child.Value) {
			case "proxy", "dialer-proxy", "empty-fallback":
				value := n.Content[i+1]
				if value.Kind == yaml.AliasNode {
					value = value.Alias
				}
				d.used[value.Value] = true
			}
		}
		if _, fragment, ok := strings.Cut(child.Value, "#"); ok {
			if parsed, err := url.Parse("#" + fragment); err == nil {
				for name := range strings.SplitSeq(parsed.Fragment, "&") {
					d.used[name] = true
				}
			}
		}
		d.collectIndirectReferences(child)
	}
}

func (d *profileDoctor) checkRules(entries []string, list *yaml.Node) {
	seen, domains, suffixes := map[string]int{}, map[string]int{}, map[string]int{}
	match := 0
	for i, raw := range entries {
		item := doctorItem(list, i)
		kind, payload, target, params := common.ParseRulePayload(raw, true)
		if target == "" || (kind != "MATCH" && payload == "") {
			d.add("invalidRule", "", item)
			continue
		}
		if kind == "SUB-RULE" {
			if _, ok := d.SubRules[target]; !ok {
				d.add("missingSubRule", target, item)
			}
		} else {
			d.reference(target, item)
		}
		// Geo rules (including ones inside logic rules) initialize on-disk
		// databases in their constructors. Never instantiate them here.
		switch kind {
		case "GEOSITE", "GEOIP", "SRC-GEOIP", "IP-ASN", "SRC-IP-ASN", "AND", "OR", "NOT", "SUB-RULE":
		default:
			rule, err := rules.ParseRule(kind, payload, target, params, nil)
			if err != nil {
				d.add("invalidRule", "", item)
				continue
			}
			for _, name := range rule.ProviderNames() {
				if _, ok := d.RuleProvider[name]; !ok {
					d.add("missingProvider", name, item)
				}
			}
		}
		line := doctorLine(item)
		if line == 0 {
			continue
		}
		if first := seen[raw]; first != 0 {
			d.findings = append(d.findings, doctorFinding{Code: "duplicateRule", Line: line, RelatedLine: first})
			continue
		}
		seen[raw] = line
		earlier := match
		host := ""
		if kind == "DOMAIN" || kind == "DOMAIN-SUFFIX" {
			host = strings.ToLower(payload)
			consider := func(line int) {
				if line > 0 && (earlier == 0 || line < earlier) {
					earlier = line
				}
			}
			if kind == "DOMAIN" {
				consider(domains[host])
			}
			// Check label boundaries, so example.com never covers notexample.com.
			for suffix := host; suffix != ""; _, suffix, _ = strings.Cut(suffix, ".") {
				consider(suffixes[suffix])
			}
		}
		if earlier != 0 {
			d.findings = append(d.findings, doctorFinding{Code: "shadowedRule", Line: line, RelatedLine: earlier})
			continue
		}
		// Other destinations can fall through (PASS, rematch, a group
		// selecting PASS or a proxy without UDP support).
		switch target {
		case "DIRECT", "REJECT", "REJECT-DROP", "COMPATIBLE":
			switch kind {
			case "MATCH":
				match = line
			case "DOMAIN":
				domains[host] = line
			case "DOMAIN-SUFFIX":
				suffixes[host] = line
			}
		}
	}
}
