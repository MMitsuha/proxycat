package libmihomo

import (
	"encoding/json"
	"fmt"
	"net/url"
	"regexp"
	"slices"
	"strings"

	"go.yaml.in/yaml/v3"
)

// All formats lower to the same small set of native fields. In particular, no
// third-party general, proxy, certificate or network permission keys pass through.
type importedMITM struct {
	Enable  bool             `yaml:"enable"`
	Domain  []string         `yaml:"domain,omitempty"`
	Exclude []string         `yaml:"exclude-domain,omitempty"`
	Ports   []uint16         `yaml:"ports,omitempty"`
	Rules   []map[string]any `yaml:"rules,omitempty"`
	Jobs    []map[string]any `yaml:"jobs,omitempty"`
}

type moduleImporter struct {
	input         moduleInput
	out           moduleOutput
	values        map[string]string
	stashArgs     map[string]any
	types         map[string]string
	scripts       map[scriptKey]*sharedScript
	tls, http     importedMITM
	line          int
	pendingRules  bool
	pendingHTTP   []string
	declaredHosts bool
	size          int
	err           error
}

func parseExternalModule(input moduleInput) (moduleOutput, error) {
	m := moduleImporter{input: input, values: map[string]string{}}
	m.tls.Enable = true
	m.http.Enable = true
	source := strings.TrimPrefix(input.Source, "\uFEFF")
	origin, _ := url.Parse(input.URL)
	path := ""
	if origin != nil {
		path = strings.ToLower(origin.Path)
	}
	if strings.HasSuffix(path, ".stoverride") || stashModuleKey.MatchString(source) {
		m.stash(source)
	} else {
		m.sections(source, path)
	}
	if m.err != nil {
		return m.out, m.err
	}
	m.inferPlainHTTP()
	tls, plain := m.tls, m.http
	// Only explicit :* exclusions can become global bypasses. A default
	// or fixed port exclusion stays local to the module's own rules.
	if len(tls.Domain) == 0 && len(tls.Rules) == 0 && !m.pendingRules {
		for _, s := range m.out.ExtraScopes {
			if !s.Plain && s.Port == 0 && len(s.Exclude) > 0 && m.policyAllowed() {
				m.out.Bypass = s.Exclude
			}
		}
	}
	for _, rule := range tls.Rules {
		if pattern, ok := rule["url"].(string); ok {
			rule["url"] = normalizeImportedPattern(pattern)
		}
	}
	if len(tls.Rules) > 0 || m.pendingRules {
		if len(tls.Domain) == 0 && len(plain.Domain) == 0 {
			return m.out, fmt.Errorf("module rewrites require an explicit MITM or HTTP host list")
		}
		if len(plain.Domain) > 0 {
			plain.Rules = tls.Rules
			if len(tls.Domain) == 0 {
				tls.Rules = nil
			}
		}
	}
	if len(tls.Rules)+len(plain.Rules)+len(tls.Jobs)+len(m.out.ScriptURLs)+len(m.out.FileURLs)+len(m.out.Panels) == 0 && !m.out.Routes.hasPolicy() {
		return m.out, fmt.Errorf("no supported module rules or scripts")
	}
	// Keep the HTTP and HTTPS host filters independent, even when the
	// corresponding rule patterns happen to be the same.
	blocks := map[string]importedMITM{}
	if len(tls.Rules) > 0 || len(tls.Jobs) > 0 {
		if len(tls.Rules) == 0 {
			tls.Domain = nil
			tls.Exclude = nil
			tls.Ports = nil
		}
		blocks["mitm"] = tls
	}
	if len(plain.Rules) > 0 {
		blocks["mitm-http"] = plain
	}
	if len(blocks) > 0 {
		raw, err := yaml.Marshal(blocks)
		if err != nil {
			return m.out, err
		}
		m.out.YAML = string(raw)
	}
	return m.out, nil
}

var stashModuleKey = regexp.MustCompile(`(?m)^(?:http|script-providers|cron|rules|hosts|tiles):[ \t]*(?:$|[\r\n#{\[])`)
var qxRoute = regexp.MustCompile(`(?i)^(?:(?:host|domain)(?:-suffix|-keyword|-wildcard)?|ip-cidr6?|ip6-cidr|and|or|not|geoip|final|match|user-agent|ip-asn)\s*,`)
var qxFilterPrefix = regexp.MustCompile(`(?i)^(?:host(?:-suffix|-keyword|-wildcard)?|ip6-cidr)\s*,`)
var profileVersionRequired = regexp.MustCompile(`(?i)^#!profile-version-required\s+([0-9]+)\s+(.+)$`)
var surgeRequirement = regexp.MustCompile(`^'[{]{3}([^{}']+)[}]{3}'\s*(==|!=)\s*'([^']*)'$`)

// Some ICU-style resource lists escape underscores. Leave escaped backslashes
// intact: the same spelling after a literal backslash has a different meaning.
func normalizeImportedPattern(pattern string) string {
	if !strings.Contains(pattern, `\_`) {
		return pattern
	}
	var b strings.Builder
	for i := 0; i < len(pattern); i++ {
		if pattern[i] == '\\' && i+1 < len(pattern) {
			if pattern[i+1] != '_' {
				b.WriteByte('\\')
			}
			i++
		}
		b.WriteByte(pattern[i])
	}
	return b.String()
}

var externalHost = regexp.MustCompile("^(?:[+*][.])?[a-z0-9_][a-z0-9_-]*(?:[.][a-z0-9_][a-z0-9_-]*)+$")

type modulePortScope struct {
	Plain            bool
	Port             uint16
	Domains, Exclude []string
}

func (m *moduleImporter) addSize(delta int) bool {
	m.size += delta
	if m.size > 4<<20 {
		m.err = fmt.Errorf("expanded module is too large")
		return false
	}
	return true
}

func isValidHTTPSURL(ref *url.URL) bool {
	return ref != nil && ref.Scheme == "https" && ref.Hostname() != "" && ref.User == nil
}

func isModuleBoolTrue(s string) bool {
	return strings.EqualFold(s, "true") || s == "1"
}

func (m *moduleImporter) resolveHTTPSResource(raw string, checkLength bool, parseWarn, schemeWarn string) (*url.URL, bool) {
	ref, err := url.Parse(raw)
	if err != nil || raw == "" || (checkLength && (len(raw) > 4096 || strings.ContainsAny(raw, " \r\n\t"))) {
		m.warn(parseWarn)
		return nil, false
	}
	if base, err := url.Parse(m.input.URL); err == nil && !ref.IsAbs() && base.IsAbs() {
		ref = base.ResolveReference(ref)
	}
	if !isValidHTTPSURL(ref) {
		m.warn(schemeWarn)
		return nil, false
	}
	ref.Fragment = ""
	return ref, true
}

func (m *moduleImporter) registerResourceURL(list *[]string, address, kind string) bool {
	if slices.Contains(*list, address) {
		return true
	}
	if len(*list) >= 64 {
		m.err = fmt.Errorf("module exceeds 64 %s resources", kind)
		return false
	}
	*list = append(*list, address)
	return true
}

func (m *moduleImporter) warn(reason string) {
	if len(m.out.Warnings) < 100 {
		m.out.Warnings = append(m.out.Warnings, fmt.Sprintf("Line %d: %s", m.line, reason))
	}
}

func (m *moduleImporter) hosts(raw string, http bool) {
	m.addHosts(raw, http, false)
}

func (m *moduleImporter) addHosts(raw string, http, forceExclude bool) {
	m.declaredHosts = true
	scope, standard := &m.tls, uint16(443)
	if http {
		scope, standard = &m.http, 80
	}
	for _, item := range strings.Fields(strings.ReplaceAll(raw, ",", " ")) {
		host := strings.ToLower(unquoteModule(item))
		if host == "%append%" || host == "%insert%" {
			continue
		}
		host, exclude := strings.CutPrefix(host, "-")
		exclude = exclude || forceExclude
		host, port, ok := splitModuleHost(host, standard)
		if !ok {
			m.err = fmt.Errorf("line %d: invalid address or module port", m.line)
			return
		}
		if !validModuleHost(host) {
			if exclude {
				m.err = fmt.Errorf("line %d: unsupported host exclusion", m.line)
				return
			}
			m.warn("skipped unsupported or overly broad hostname")
			continue
		}
		if len(scope.Ports) == 0 && !exclude {
			scope.Ports = []uint16{port}
		}
		domains, exclusions := &scope.Domain, &scope.Exclude
		if len(scope.Ports) == 0 || scope.Ports[0] != port {
			i := slices.IndexFunc(m.out.ExtraScopes, func(s modulePortScope) bool { return s.Plain == http && s.Port == port })
			if i < 0 {
				i = len(m.out.ExtraScopes)
				if i >= 64 {
					m.err = fmt.Errorf("module exceeds port scope limit")
					return
				}
				m.out.ExtraScopes = append(m.out.ExtraScopes, modulePortScope{Plain: http, Port: port})
			}
			extra := &m.out.ExtraScopes[i]
			domains, exclusions = &extra.Domains, &extra.Exclude
		}
		list := domains
		if exclude {
			list = exclusions
		}
		if len(*list) >= 4096 {
			m.err = fmt.Errorf("module exceeds domain limit")
			return
		}
		if !slices.Contains(*list, host) {
			*list = append(*list, host)
		}
	}
}

func (m *moduleImporter) parameter(p moduleParameter) {
	if p.Key == "" || strings.ContainsAny(p.Key, "{}\r\n") {
		m.warn("invalid argument name")
		return
	}
	if _, exists := m.values[p.Key]; exists {
		m.warn("duplicate argument")
		return
	}
	if p.Title == "" {
		p.Title = p.Key
	}
	if p.Kind == "" {
		p.Kind = "text"
		if p.Default == "true" || p.Default == "false" {
			p.Kind = "toggle"
		}
	}
	m.out.Parameters = append(m.out.Parameters, p)
	value, found := m.input.Values[p.Key]
	if !found {
		value = p.Default
	}
	if len(value) > 4096 || strings.ContainsAny(value, "\r\n\x00") || (p.Kind == "choice" && !slices.Contains(p.Choices, value)) ||
		(p.Kind == "toggle" && value != "true" && value != "false") {
		m.err = fmt.Errorf("line %d: invalid module argument", m.line)
		return
	}
	m.values[p.Key] = value
}

var modulePlaceholder = regexp.MustCompile("[{][{][{][^{}]+[}][}][}]|[$]?[{][^{}[:space:]]+[}]")

func (m *moduleImporter) fill(text string) string {
	if !strings.Contains(text, "{") {
		return text
	}
	return modulePlaceholder.ReplaceAllStringFunc(text, func(token string) string {
		if m.err != nil {
			return ""
		}
		surge := strings.HasPrefix(token, "{{{")
		key := strings.TrimSpace(strings.Trim(strings.TrimPrefix(token, "$"), "{}"))
		key, stash := strings.CutPrefix(key, "args.")
		jsonValue := stash && m.out.Format == "Stash" && strings.HasSuffix(key, "|json")
		if jsonValue {
			key = strings.TrimSuffix(key, "|json")
		}
		value, defined := m.values[key]
		if !defined || (!surge && !stash && m.out.Format != "Loon") {
			// Quantifiers such as {1,3} in URL regexes are not parameters.
			if surge || stash {
				m.err = fmt.Errorf("line %d: undeclared module argument", m.line)
			}
			return token
		}
		if jsonValue {
			// Stash encodes the argument, not the entire surrounding template.
			encoded, err := json.Marshal(m.stashArgs[key])
			if err != nil {
				m.err = fmt.Errorf("line %d: invalid Stash argument", m.line)
				return ""
			}
			value = string(encoded)
		}
		if !m.addSize(len(value)) {
			return ""
		}
		return value
	})
}

func (m *moduleImporter) sections(text, path string) {
	type entry struct {
		number                     int
		section, text, requirement string
		versioned                  bool
	}
	var entries []entry
	m.out.Format = "Surge"
	if strings.HasSuffix(path, ".plugin") || strings.HasSuffix(path, ".lpx") {
		m.out.Format = "Loon"
	}
	// Argument declarations may follow the rules referencing them.
	section := ""
	for i, raw := range strings.Split(text, "\n") {
		if m.err != nil {
			return
		}
		m.line = i + 1
		line := strings.TrimSpace(raw)
		versioned := false
		if match := profileVersionRequired.FindStringSubmatch(line); match != nil {
			// Only the v10 panel script form is known to work here.
			if section != "script" || match[1] != "10" {
				m.warn("unsupported profile version requirement")
				continue
			}
			line, versioned = strings.TrimSpace(match[2]), true
		}
		if !versioned && strings.HasPrefix(line, "#!") {
			key, val, _ := strings.Cut(line[2:], "=")
			key, val = strings.ToLower(strings.TrimSpace(key)), strings.TrimSpace(val)
			switch key {
			case "name":
				m.out.Name = val
			case "desc":
				m.out.Description = val
			case "arguments":
				for _, pair := range moduleTokens(val, ',') {
					name, def, _ := strings.Cut(pair, ":")
					m.parameter(moduleParameter{Key: unquoteModule(name), Default: unquoteModule(def)})
				}
			case "input", "select", "switch":
				m.legacyLoonParameter(key, val)
			}
			continue
		}
		content := withoutModuleComment(line)
		comment := strings.TrimSpace(line[len(content):])
		line = content
		if line == "" {
			continue
		}
		if !versioned && strings.HasPrefix(line, "[") && strings.HasSuffix(line, "]") {
			section = strings.ToLower(strings.Join(strings.Fields(line[1:len(line)-1]), ""))
			switch section {
			case "argument", "rewrite":
				m.out.Format = "Loon"
			case "rewrite_local", "task_local", "filter_local":
				m.out.Format = "Quantumult X"
			}
			continue
		}
		if section == "argument" {
			name, rest, _ := strings.Cut(line, "=")
			m.loonParameter(name, moduleTokens(rest, ','))
			continue
		}
		e := entry{number: m.line, section: section, text: line, versioned: versioned}
		if strings.HasPrefix(comment, "//!REQUIREMENT") || strings.HasPrefix(comment, "#!REQUIREMENT") {
			e.requirement = comment
		}
		if section == "" || section == "rewrite_local" {
			fields := strings.Fields(line)
			if section == "" && isModuleTaskSnippet(fields) {
				m.out.Format = "Quantumult X"
				e.section = "task_local"
				entries = append(entries, e)
				continue
			}
			if len(fields) > 1 && (strings.EqualFold(fields[1], "url") || strings.Contains(strings.ToLower(line), " url-and-header ")) {
				m.out.Format = "Quantumult X"
			} else if section == "" && qxFilterPrefix.MatchString(line) {
				m.out.Format = "Quantumult X"
			}
		}
		entries = append(entries, e)
	}
	for _, e := range entries {
		if m.err != nil {
			return
		}
		m.line = e.number
		if e.requirement != "" && !m.meetsRequirement(e.requirement) {
			continue
		}
		section := e.section
		if !e.versioned && (section == "rewrite" || section == "script" || section == "urlrewrite") && (loonIf.MatchString(e.text) || (section == "script" && loonThen.MatchString(e.text))) {
			m.out.Format = "Loon"
			m.conditionalLine(e.text, section == "script")
			continue
		}
		if section == "script" {
			m.scriptLine(e.text, e.versioned)
			continue
		}
		line := strings.TrimSpace(m.fill(e.text))
		if line == "" || strings.HasPrefix(line, "#") || strings.HasPrefix(line, ";") || strings.HasPrefix(line, "//") {
			continue
		}
		key, value, hasValue := strings.Cut(line, "=")
		key = strings.ToLower(strings.TrimSpace(key))
		switch {
		case hasValue && key == "hostname" && (section == "mitm" || section == "" || section == "rewrite_local"):
			m.hosts(value, false)
		case hasValue && key == "hostname-disabled" && section == "mitm":
			m.addHosts(value, false, true)
		case hasValue && key == "force-http-engine-hosts" && section == "general":
			m.hosts(value, true)
		case section == "panel":
			m.panel(line)
		case section == "rule" || section == "filter_local" || section == "" && qxRoute.MatchString(line):
			m.routeRule(line, e.text)
		case section == "host" && hasValue:
			m.routeHost(key, strings.TrimSpace(value))
		case section == "task_local":
			m.task(line)
		case section == "maplocal":
			m.mapLocal(line)
		case section == "urlrewrite" || section == "rewrite" || section == "rewrite_local" || section == "bodyrewrite" || section == "headerrewrite" || section == "":
			m.rewriteLine(line, section == "bodyrewrite")
		default:
			m.warn("unsupported section or setting")
		}
	}
}

// Compare the declared parameter directly. Evaluating filled expressions
// would let quotes in a value change the condition. Unknown guards skip
// the entire entry, including resource discovery.
func (m *moduleImporter) meetsRequirement(comment string) bool {
	_, expression, _ := strings.Cut(comment, "!REQUIREMENT")
	match := surgeRequirement.FindStringSubmatch(unquoteModule(expression))
	if match != nil {
		if value, found := m.values[strings.TrimSpace(match[1])]; found {
			return (value == match[3]) == (match[2] == "==")
		}
	}
	m.warn("unsupported Surge requirement")
	return false
}

// Return len(s) for an unterminated quote. Only strict token lists reject it.
func moduleQuoteEnd(s string, start int) int {
	// Some Map Local bodies put unescaped JSON inside quotes. Respect the
	// whole JSON value so its spaces, commas and comment markers stay data.
	if s[start] == '"' && start+2 < len(s) && (s[start+1] == '{' || s[start+1] == '[') {
		var raw json.RawMessage
		if json.NewDecoder(strings.NewReader(s[start+1:])).Decode(&raw) == nil {
			if end := start + 1 + len(raw); end < len(s) && s[end] == '"' {
				return end
			}
		}
	}
	for i := start + 1; i < len(s); i++ {
		if s[i] == '\\' {
			if s[start] != '`' || (i+1 < len(s) && s[i+1] == '`') {
				i++
			}
		} else if s[i] == s[start] {
			return i
		}
	}
	return len(s)
}

func withoutModuleComment(line string) string {
	for i := 0; i < len(line); i++ {
		c := line[i]
		if c == '\\' {
			i++
			continue
		}
		if c == '\'' || c == '"' || c == '`' {
			i = moduleQuoteEnd(line, i)
			continue
		}
		if (i == 0 || line[i-1] == ' ' || line[i-1] == '\t') && (c == '#' || c == ';' || strings.HasPrefix(line[i:], "//")) {
			return strings.TrimSpace(line[:i])
		}
	}
	return line
}

func (m *moduleImporter) legacyLoonParameter(kind, val string) {
	m.out.Format = "Loon"
	parts := moduleTokens(val, ',')
	if len(parts) == 0 || kind == "select" && len(parts) < 2 {
		m.warn("invalid argument")
		return
	}
	name := unquoteModule(parts[0])
	parts[0] = kind
	m.loonParameter(name, parts)
}

func (m *moduleImporter) loonParameter(name string, parts []string) {
	if len(parts) < 1 {
		m.warn("invalid argument")
		return
	}
	p := moduleParameter{Key: strings.TrimSpace(name)}
	if m.types == nil {
		m.types = make(map[string]string)
	}
	var values []string
	for _, item := range parts[1:] {
		k, v, ok := strings.Cut(item, "=")
		if !ok {
			values = append(values, unquoteModule(item))
			continue
		}
		if strings.TrimSpace(k) == "tag" {
			p.Title = unquoteModule(v)
		}
		if strings.EqualFold(strings.TrimSpace(k), "type") && strings.EqualFold(unquoteModule(v), "number") {
			m.types[p.Key] = "number"
		}
	}
	if len(values) > 0 {
		p.Default = values[0]
	}
	switch strings.ToLower(parts[0]) {
	case "switch":
		m.types[p.Key] = "boolean"
		p.Kind = "toggle"
		if p.Default == "" {
			p.Default = "false"
		}
	case "select":
		p.Kind = "choice"
		p.Choices = values
	case "input":
		p.Kind = "text"
	default:
		m.warn("unsupported argument type")
		return
	}
	m.parameter(p)
}

// Tokenize either a positional rule or a comma-separated option list. Regex
// escapes must survive, and commas inside JSON or regex quantifiers are data.
func moduleTokens(s string, separator byte) []string {
	return splitModuleTokens(s, separator, false)
}

func splitModuleTokens(s string, separator byte, strict bool) []string {
	var tokens []string
	start, depth := 0, 0
	for i := 0; i < len(s); i++ {
		c := s[i]
		if c == '\\' {
			i++
			continue
		}
		if c == '\'' || c == '"' || c == '`' {
			i = moduleQuoteEnd(s, i)
			if strict && i == len(s) {
				return nil
			}
			continue
		}
		if separator == ',' {
			switch c {
			case '{', '[', '(':
				depth++
			case '}', ']', ')':
				if depth > 0 {
					depth--
				} else if strict {
					return nil
				}
			}
		}
		if depth == 0 && (c == separator || (separator == ' ' && c == '\t')) {
			if token := strings.TrimSpace(s[start:i]); token != "" {
				tokens = append(tokens, token)
			} else if strict {
				return nil
			}
			start = i + 1
		}
	}
	token := strings.TrimSpace(s[start:])
	if strict && (depth != 0 || token == "") {
		return nil
	}
	if token != "" {
		tokens = append(tokens, token)
	}
	return tokens
}

func unquoteModule(value string) string {
	v := strings.TrimSpace(value)
	if len(v) >= 2 && (v[0] == '"' || v[0] == '\'' || v[0] == '`') && v[len(v)-1] == v[0] {
		if v[0] == '"' && (v[1] == '{' || v[1] == '[') && json.Valid([]byte(v[1:len(v)-1])) {
			return v[1 : len(v)-1]
		}
		q := v[:1]
		return strings.ReplaceAll(v[1:len(v)-1], "\\"+q, q)
	}
	return v
}

func moduleOptions(raw string) map[string]string {
	options := map[string]string{}
	for _, value := range moduleTokens(raw, ',') {
		key, val, ok := strings.Cut(value, "=")
		if ok {
			options[strings.ToLower(strings.TrimSpace(key))] = unquoteModule(val)
		}
	}
	return options
}
