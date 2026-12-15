package libmihomo

import (
	"fmt"
	"net/url"
	"path"
	"slices"
	"strings"

	"github.com/metacubex/mihomo/component/scriptjob"
	"github.com/metacubex/mihomo/rewrite"
	"go.yaml.in/yaml/v3"
)

type scriptKey struct {
	source, family string
	job, object    bool
}

// The first occurrence in the emitted YAML owns the scalar. Subsequent
// references (including plain HTTP versus HTTPS) use a YAML alias.
type sharedScript struct {
	node     yaml.Node
	argument string
	written  bool
}

func (s *sharedScript) MarshalYAML() (any, error) {
	if s.written {
		return &yaml.Node{Kind: yaml.AliasNode, Value: s.node.Anchor, Alias: &s.node}, nil
	}
	s.written = true
	return &s.node, nil
}

func (m *moduleImporter) scriptLine(line string) {
	words := moduleTokens(line, ' ')
	if len(words) == 0 {
		m.warn("invalid script declaration")
		return
	}
	kind := strings.ToLower(words[0])
	if len(words) > 1 && strings.HasPrefix(words[1], "=") {
		kind = ""
	}
	var opts map[string]string
	var name string
	switch kind {
	case "http-request", "http-response", "cron", "generic", "network-changed", "event":
		if len(words) < 2 {
			m.warn("incomplete script declaration")
			return
		}
		end := 2
		if kind == "generic" || kind == "network-changed" {
			end = 1
		}
		if kind == "cron" {
			// Loon accepts both quoted expressions and an arbitrary number
			// of fields up to the first key=value option.
			for end < len(words) && !strings.Contains(words[end], "=") && (end+1 == len(words) || !strings.HasPrefix(words[end+1], "=")) {
				end++
			}
		}
		opts = moduleOptions(strings.Join(words[end:], " "))
		opts["type"] = kind
		if kind == "cron" {
			opts["cronexp"] = unquoteModule(strings.Join(words[1:end], " "))
		} else if kind == "event" {
			opts["event-name"] = words[1]
		} else if kind != "generic" && kind != "network-changed" {
			opts["pattern"] = words[1]
		}
		name = opts["tag"]
	default:
		var rest string
		name, rest, _ = strings.Cut(line, "=")
		opts = scriptOptions(rest)
	}
	m.addScript(strings.TrimSpace(name), opts, "")
}

// Unquoted Surge cronexp values can include list commas. Keep those fields
// together until an actual named option starts.
func scriptOptions(raw string) map[string]string {
	opts := make(map[string]string)
	previous := ""
	for _, part := range moduleTokens(raw, ',') {
		key, value, ok := strings.Cut(part, "=")
		if !ok {
			if previous == "cronexp" || previous == "cron" {
				opts[previous] += "," + part
			}
			continue
		}
		previous = strings.ToLower(strings.TrimSpace(key))
		opts[previous] = unquoteModule(value)
	}
	return opts
}

func isModuleTaskSnippet(fields []string) bool {
	if len(fields) < 2 || strings.EqualFold(fields[1], "url") {
		return false
	}
	for i := 1; i < len(fields) && i <= 8; i++ {
		if strings.HasPrefix(fields[i], "https://") {
			return i >= 5 || strings.HasPrefix(fields[0], "@") || strings.HasPrefix(strings.ToLower(fields[0]), "event-") || strings.HasPrefix(fields[0], `"`) || strings.HasPrefix(fields[0], "'")
		}
	}
	return false
}

func (m *moduleImporter) task(line string) {
	// A cron field can itself contain commas, e.g. "0 6,18 * * *".
	start := strings.Index(line, "https://")
	if start < 0 {
		m.warn("expected an HTTPS task script")
		return
	}
	items := moduleTokens(line[start:], ',')
	if len(items) == 0 {
		m.warn("invalid task declaration")
		return
	}
	expression := unquoteModule(line[:start])
	opts := moduleOptions(strings.Join(items[1:], ","))
	switch strings.ToLower(expression) {
	case "event-network":
		opts["type"] = "network-changed"
	case "event-interaction":
		opts["type"] = "generic"
	case "event-notification":
		opts["type"] = "event"
		opts["event-name"] = "notification"
	default:
		opts["type"] = "cron"
		opts["cronexp"] = expression
	}
	opts["script-path"] = items[0]
	m.addScript(opts["tag"], opts, "")
}

func (m *moduleImporter) addScript(name string, opts map[string]string, source string) {
	switch strings.ToLower(opts["enabled"]) {
	case "false", "0", "no":
		m.warn("disabled script")
		return
	case "true", "1", "yes", "":
	default:
		m.warn("unknown script enabled value")
		return
	}
	kind := strings.ToLower(opts["type"])
	if kind == "" && opts["script-path"] != "" && opts["pattern"] == "" {
		kind = "generic"
	}
	event := strings.ToLower(opts["event-name"])
	if event == "" {
		event = strings.ToLower(opts["event"])
	}
	if kind == "event" {
		switch event {
		case "network-changed", "network-change", "start", "wake", "engine-started", "profile-reloaded", "notification":
		default:
			m.warn("unsupported event trigger")
			return
		}
	}
	job := kind == "cron" || kind == "generic" || kind == "network-changed" || kind == "event"
	pattern := opts["pattern"]
	if !job && ((kind != "http-request" && kind != "http-response") || pattern == "") {
		m.warn("unsupported script type or missing pattern")
		return
	}
	if kind == "cron" {
		expression := opts["cronexp"]
		if expression == "" {
			expression = opts["cron"]
		}
		for _, key := range []string{"timezone", "time-zone", "tz"} {
			if zone := opts[key]; zone != "" {
				if strings.ContainsAny(zone, " \t\r\n") {
					m.warn("invalid cron time zone")
					return
				}
				expression = "CRON_TZ=" + zone + " " + expression
				break
			}
		}
		if _, err := scriptjob.ParseSchedule(expression); err != nil {
			m.warn("invalid cron schedule: " + err.Error())
			return
		}
		opts["cronexp"] = expression
	}
	if source == "" {
		ref, err := url.Parse(opts["script-path"])
		if err != nil || opts["script-path"] == "" {
			m.warn("missing or malformed script URL")
			return
		}
		if base, err := url.Parse(m.input.URL); err == nil && !ref.IsAbs() && base.IsAbs() {
			ref = base.ResolveReference(ref)
		}
		if ref.Scheme != "https" || ref.Hostname() == "" || ref.User != nil {
			m.warn("script requires an HTTPS URL without credentials")
			return
		}
		ref.Fragment = ""
		address := ref.String()
		if name == "" {
			name = path.Base(ref.Path)
		}
		if !slices.Contains(m.out.ScriptURLs, address) {
			if len(m.out.ScriptURLs) >= 64 {
				m.err = fmt.Errorf("module exceeds 64 script resources")
				return
			}
			m.out.ScriptURLs = append(m.out.ScriptURLs, address)
		}
		var ready bool
		source, ready = m.input.Scripts[address]
		if !ready {
			m.pendingRules = m.pendingRules || !job
			if !job {
				m.pendingHTTP = append(m.pendingHTTP, pattern)
			}
			return
		}
		if strings.TrimSpace(source) == "" {
			m.err = fmt.Errorf("line %d: empty module script", m.line)
			return
		}
	}
	if len(source) > rewrite.MaxModuleScriptBytes {
		m.err = fmt.Errorf("line %d: module script exceeds 2 MiB", m.line)
		return
	}
	if m.scripts == nil {
		m.scripts = make(map[scriptKey]*sharedScript)
	}
	key := scriptKey{source: source, family: strings.ReplaceAll(m.out.Format, " ", ""), job: job, object: opts["__typed-argument"] == "true"}
	script := m.scripts[key]
	if script == nil {
		adapter := rewrite.CompatScript
		if key.object {
			adapter = rewrite.CompatScriptObject
		}
		code := adapter(source, opts["argument"], key.family, job)
		m.size += len(code)
		// The task and HTTP adapters have distinct entry points but their
		// common input is still a single module resource.
		other := key
		other.job = !job
		if m.scripts[other] != nil {
			m.size -= len(source)
		}
		if m.size > 4<<20 {
			m.err = fmt.Errorf("expanded module is too large")
			return
		}
		script = &sharedScript{argument: opts["argument"], node: yaml.Node{Kind: yaml.ScalarNode, Tag: "!!str", Anchor: fmt.Sprintf("script%d", len(m.scripts)), Value: code}}
		m.scripts[key] = script
	}
	entry := map[string]any{"script": script}
	if opts["argument"] != script.argument {
		entry["script-argument"] = opts["argument"]
	}
	// The source URL and intercepted hosts are not outbound authorizations.
	if len(m.input.NetworkHosts) > 0 {
		entry["network-hosts"] = m.input.NetworkHosts
	}
	if job {
		if name == "" {
			name = fmt.Sprintf("Script %d", m.line)
		}
		entry["name"] = name
		entry["kind"] = kind
		if kind == "event" {
			entry["event"] = event
		}
		if kind == "cron" {
			entry["cron"] = opts["cronexp"]
		}
		m.tls.Jobs = append(m.tls.Jobs, entry)
		return
	}
	action := strings.TrimPrefix(kind, "http-") + "-js"
	binaryMode := opts["binary-mode"]
	if binaryMode == "" {
		binaryMode = opts["binary-body-mode"]
	}
	if strings.EqualFold(binaryMode, "true") || binaryMode == "1" {
		action += "-binary"
	}
	entry["url"] = pattern
	entry["action"] = action
	if name != "" {
		entry["description"] = name
	}
	m.tls.Rules = append(m.tls.Rules, entry)
}
