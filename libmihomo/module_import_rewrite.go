package libmihomo

import (
	"regexp"
	"strconv"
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
		if qx && (op == "302" || op == "307") {
			url, location, ok := qxRedirect(pattern, args[0])
			if !ok {
				m.warn("unsupported QX redirect pattern or replacement")
				return
			}
			rule["url"], rule["new"] = url, location
		} else if m.out.Format == "Stash" && rule["action"] == "transparent" &&
			strings.HasPrefix(pattern, "^http") && strings.HasSuffix(pattern, "/") && !strings.Contains(pattern, "|") &&
			strings.HasSuffix(args[0], "/") && !strings.Contains(args[0], "$") {
			// A fixed transparent prefix keeps the path and query suffix.
			n, ok := nextURLCapture(pattern)
			if !ok {
				m.warn("unsupported transparent URL prefix")
				return
			}
			captureURLSuffix(rule, pattern, args[0], n, ".*", "")
		} else {
			rule["new"] = args[0]
		}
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
		oldPattern := args[0]
		if qx && (op == "request-header" || op == "response-header") {
			// The engine serializes only the fields, without a request/status
			// line. Do not silently match a request-line edit against a field.
			if strings.Contains(oldPattern, `\sHTTP/1`) || strings.Contains(oldPattern, `\sHTTP\/1`) {
				if op == "request-header" && qxAppendQuery(rule, pattern, oldPattern, args[1]) {
					m.tls.Rules = append(m.tls.Rules, rule)
					return
				}
				m.warn("unsupported QX request/status line rewrite")
				return
			}
			// Do not consume the preceding field's terminator if the
			// replacement doesn't reinsert it.
			if rest, ok := strings.CutPrefix(oldPattern, `(\r\n)`); ok {
				oldPattern = `((?m:^))` + rest
				if strings.HasPrefix(args[1], "$1") {
					oldPattern = `(\A|\r\n)` + rest
				}
			} else if rest, ok := strings.CutPrefix(oldPattern, `\r\n`); ok {
				oldPattern = `(?m:^)` + rest
			}
		}
		rule["old"] = oldPattern
		rule["new"] = args[1]
	default:
		m.warn("unsupported or malformed rewrite action")
		return
	}
	m.tls.Rules = append(m.tls.Rules, rule)
}

// Native templates validate the fixed origin both before and after expansion.
func captureURLSuffix(rule map[string]any, pattern, target string, slot int, suffix, addition string) {
	n := strconv.Itoa(slot)
	rule["url"] = pattern + "(?<" + n + ">" + suffix + `)\z`
	rule["action"] = "transparent"
	rule["url-template"] = true
	rule["new"] = target + "${" + n + "}" + addition
}

var qxQueryAddition = regexp.MustCompile(`^&[A-Za-z0-9_.~-]+=[A-Za-z0-9_.~-]*$`)

// The common request-line operation appends a query parameter. Only lower
// this exact shape, and require a literal HTTPS origin as well as the
// original pattern so a URL embedded in another site's query cannot match.
func qxAppendQuery(rule map[string]any, pattern, old, replacement string) bool {
	addition, ok := strings.CutSuffix(replacement, " HTTP/1.1$1")
	if !ok || old != `\sHTTP/1\.1(\r\n)` || !qxQueryAddition.MatchString(addition) {
		return false
	}
	plain := strings.ReplaceAll(strings.TrimPrefix(pattern, "^"), `\/`, "/")
	rest, https := strings.CutPrefix(plain, "https://")
	host, _, path := strings.Cut(rest, "/")
	host, valid := moduleRouteName(strings.ReplaceAll(host, `\.`, "."))
	if !https || !path || !valid {
		return false
	}
	n, ok := nextURLCapture(pattern)
	if !ok {
		return false
	}
	origin := "https://" + host + "/"
	captureURLSuffix(rule, `\A(?=`+pattern+")"+regexp.QuoteMeta(origin), origin, n, `[^?#]*\?[^#]*`, addition)
	return true
}

func nextURLCapture(pattern string) (int, bool) {
	re, err := rewrite.CompileRulePattern(normalizeImportedPattern(pattern))
	if err != nil {
		return 0, false
	}
	groups := re.GetGroupNumbers()
	for i, n := range groups {
		if i != n {
			return 0, false
		}
	}
	return len(groups), len(groups) <= 99
}

var qxParameterGuard = regexp.MustCompile(`^\(\?<=&?[a-zA-Z0-9_.-]+=\)`)
var qxGroupRef = regexp.MustCompile(`\$([1-9][0-9]*)`)

// QX replaces the matched substring, whereas a native redirect supplies the
// full Location. Reserve explicit capture slots after the original groups so
// both the pattern's backreferences and the target's $n keep their meaning.
func qxRedirect(pattern, replacement string) (string, string, bool) {
	next, ok := nextURLCapture(pattern)
	if !ok || replacement == "" {
		return "", "", false
	}
	for _, ref := range qxGroupRef.FindAllStringSubmatch(replacement, -1) {
		if n, err := strconv.Atoi(ref[1]); err != nil || n >= next {
			return "", "", false
		}
	}
	if !strings.HasPrefix(pattern, "^") || strings.Contains(pattern, "|") {
		// Keep '=' literal for query substitutions. Otherwise $1 followed
		// by a numeric value like 25 would be interpreted as group $125.
		sep := ""
		if qxParameterGuard.MatchString(pattern) && !strings.Contains(pattern, "|") {
			sep = "="
		} else if replacement[0] >= '0' && replacement[0] <= '9' {
			return "", "", false
		}
		n := strconv.Itoa(next)
		pattern = `\A(?<` + n + `>.*?)` + sep + "(?:" + pattern + ")"
		replacement = "$" + n + sep + replacement
		next++
	}
	n := strconv.Itoa(next)
	return pattern + "(?<" + n + `>.*)\z`, replacement + "$" + n, true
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
