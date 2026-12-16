package libmihomo

import (
	"strings"
	"unicode/utf8"

	"github.com/metacubex/mihomo/rewrite"
)

func (m *moduleImporter) rewriteLine(line string, bodySection bool) {
	words := moduleTokens(line, ' ')
	if len(words) < 2 {
		m.warn("invalid rewrite declaration")
		return
	}
	if !strings.EqualFold(words[1], "url") {
		for i := 2; i < len(words); i++ {
			if strings.EqualFold(words[i], "url-and-header") {
				if i+1 >= len(words) || len(line) > 16<<10 {
					m.warn("invalid QX URL and header rule")
					return
				}
				pattern := unquoteModule(strings.Join(words[1:i], " "))
				if len(pattern) > 4096 || pattern == "" {
					m.warn("invalid QX head condition")
					return
				}
				start := len(m.tls.Rules)
				m.rewriteLine(words[0]+" url "+strings.Join(words[i+1:], " "), false)
				for _, rule := range m.tls.Rules[start:] {
					rule["when-any"] = [][]rewrite.RawMatch{{{Field: "request-head", Pattern: pattern}}}
				}
				return
			}
		}
	}
	// Surge puts the operation last, Loon puts it after the pattern,
	// and QX separates the pattern and operation with a literal "url".
	qx := strings.EqualFold(words[1], "url")
	if qx {
		words = append(words[:1], words[2:]...)
	}
	if len(words) < 2 {
		m.warn("missing rewrite action")
		return
	}
	phase := ""
	switch strings.ToLower(words[0]) {
	case "http-request", "http-response":
		phase = strings.TrimPrefix(strings.ToLower(words[0]), "http-")
		words = words[1:]
		if len(words) < 2 {
			m.warn("invalid rewrite declaration")
			return
		}
	case "http-request-jq", "http-response-jq":
		words[0], words[1] = words[1], words[0]
	}
	if len(words) == 3 && phase == "" {
		switch strings.ToLower(words[2]) {
		case "302", "307", "header", "transparent":
			words[1], words[2] = words[2], words[1]
		default:
			if words[1] == "-" || words[1] == "_" {
				words = append(words[:1], words[2])
			}
		}
	}
	pattern, op, args := unquoteModule(words[0]), strings.ToLower(words[1]), words[2:]
	if pattern == "" {
		m.warn("missing rule pattern")
		return
	}
	rule := map[string]any{"url": pattern, "action": op}
	// Only unquote a JQ expression as a whole. Removing quotes from its
	// individual words changes literals such as .name = "test".
	switch op {
	case "jsonjq-request-body", "http-request-jq", "request-jq", "request-body-json-jq":
		m.jsonRule(pattern, "request-json", args)
		return
	case "jsonjq-response-body", "http-response-jq", "response-jq", "response-body-json-jq":
		m.jsonRule(pattern, "response-json", args)
		return
	}
	if side, verb, ok := strings.Cut(op, "-"); ok && (side == "request" || side == "response") && (strings.HasPrefix(verb, "body-json-") || strings.HasPrefix(verb, "json-")) {
		expr := moduleJSONEdit(verb, args)
		if expr == "" {
			m.warn("invalid JSON path operation")
			return
		}
		m.jsonRule(pattern, side+"-json", []string{expr})
		return
	}
	if qx && (op == "request-header" || op == "response-header" || op == "request-body" || op == "response-body") {
		for i, word := range args {
			if i > 0 && strings.EqualFold(word, op) {
				args = []string{strings.Join(args[:i], " "), strings.Join(args[i+1:], " ")}
				break
			}
		}
	}
	for i := range args {
		args[i] = unquoteModule(args[i])
	}
	// Surge and Stash encode all search/replacement pairs on a single
	// line. Keep them in one action so later pairs see earlier changes.
	if bodySection && phase != "" {
		args = append([]string{unquoteModule(words[1])}, args...)
		op = phase + "-body-replace-regex"
	}
	if op == "request-replace-regex" || op == "response-replace-regex" || op == "request-body-replace-regex" || op == "response-body-replace-regex" {
		if len(args) == 0 || len(args)%2 != 0 || len(args) > 32 {
			m.warn("invalid body replacements")
			return
		}
		prefix, _, _ := strings.Cut(op, "-")
		rule["action"] = prefix + "-body"
		rule["old"], rule["new"] = args[0], args[1]
		if len(args) > 2 {
			var extras []rewrite.RawReplacement
			for i := 2; i < len(args); i += 2 {
				extras = append(extras, rewrite.RawReplacement{Old: args[i], New: args[i+1]})
			}
			rule["then-replace"] = extras
		}
		m.tls.Rules = append(m.tls.Rules, rule)
		return
	}
	switch {
	case op == "reject" || op == "reject-200" || op == "reject-img" || op == "reject-dict" || op == "reject-array" || op == "reject-tinygif" || op == "reject-drop" || op == "reject-no-drop":
		if len(args) > 0 {
			m.warn("unsupported reject options")
			return
		}
	case (op == "302" || op == "307" || op == "header" || op == "transparent") && len(args) == 1:
		if op == "header" {
			rule["action"] = "transparent"
		}
		rule["new"] = args[0]
	case op == "mock-response-body":
		m.mapLocal(pattern + " " + strings.Join(moduleTokens(line, ' ')[2:], " "))
		return
	case op == "simple-response" && len(args) == 1:
		m.simpleResponse(pattern, args[0])
		return
	case op == "echo-response":
		m.echoResponse(pattern, args)
		return
	case strings.HasPrefix(op, "script-") && len(args) == 1:
		var kind string
		switch op {
		case "script-request-header", "script-request-body", "script-echo-response", "script-analyze-echo-response":
			kind = "http-request"
		case "script-response-header", "script-response-body":
			kind = "http-response"
		default:
			m.warn("unsupported script rewrite")
			return
		}
		m.addScript("", map[string]string{"type": kind, "pattern": pattern, "script-path": args[0]}, "")
		return
	case strings.HasPrefix(op, "header-") || strings.HasPrefix(op, "request-header-") || strings.HasPrefix(op, "response-header-"):
		m.headerOperations(pattern, phase, op, args)
		return
	case len(args) == 2 && (op == "request-body" || op == "response-body" || op == "request-header" || op == "response-header"):
		rule["old"] = args[0]
		rule["new"] = args[1]
	default:
		m.warn("unsupported or malformed rewrite action")
		return
	}
	m.tls.Rules = append(m.tls.Rules, rule)
}

func (m *moduleImporter) jsonRule(pattern, action string, args []string) {
	expr := unquoteModule(strings.Join(args, " "))
	if key, value, ok := strings.Cut(expr, "="); ok && strings.EqualFold(strings.TrimSpace(key), "jq-path") {
		data, ready := m.cachedRewriteFile(unquoteModule(value), pattern)
		if !ready {
			return
		}
		if !utf8.Valid(data) {
			m.warn("invalid JQ file encoding")
			return
		}
		expr = strings.TrimSpace(string(data))
	}
	if expr == "" {
		m.warn("missing JQ expression")
		return
	}
	m.tls.Rules = append(m.tls.Rules, map[string]any{"url": pattern, "action": action, "new": expr})
}

func (m *moduleImporter) headerOperations(pattern, phase, op string, args []string) {
	if phase == "" {
		phase = "request"
	}
	if side, rest, ok := strings.Cut(op, "-"); ok && (side == "request" || side == "response") {
		phase, op = side, rest
	}
	operation := strings.TrimPrefix(op, "header-")
	arity := 0
	switch operation {
	case "del", "delete":
		operation = "delete"
		arity = 1
	case "add", "replace", "set":
		arity = 2
	case "replace-regex":
		arity = 3
	default:
		m.warn("unsupported header operation")
		return
	}
	if len(args) == 0 || len(args)%arity != 0 || len(args)/arity > 64 {
		m.warn("invalid header arguments")
		return
	}
	for len(args) > 0 {
		rule := map[string]any{"url": pattern, "action": phase + "-header", "operation": operation, "header": args[0], "continue": true}
		if arity == 3 {
			rule["old"] = args[1]
		}
		if arity > 1 {
			rule["new"] = args[arity-1]
		}
		m.tls.Rules = append(m.tls.Rules, rule)
		args = args[arity:]
	}
}
