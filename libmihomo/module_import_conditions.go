package libmihomo

import (
	"encoding/json"
	"regexp"
	"strconv"
	"strings"

	"github.com/metacubex/mihomo/rewrite"
)

var loonIf = regexp.MustCompile(`(?i)^(request|response)\s+if\s+`)
var loonThen = regexp.MustCompile(`(?i)^(generic|network-changed|cron\s+"[^"]+")\s+then\s+`)
var loonTerm = regexp.MustCompile(`^(\{(?:\s*\$\{[^{}]+\}\s*,?)+\}|\$\{[^{}]+\}|"(?:[^"\\]|\\.)*"|'(?:[^'\\]|\\.)*'|/(?:[^/\\]|\\.)+/[ims]*|[a-zA-Z0-9_.-]+|&&|\|\||==|~=|[=(),|])`)
var loonCaptureName = regexp.MustCompile(`^[a-zA-Z_][a-zA-Z0-9_]{0,63}$`)
var loonReference = regexp.MustCompile(`\$\{([^{}]+)\}`)
var loonHeader = regexp.MustCompile(`^(request|response)\.header\[['"]([A-Za-z0-9!#$%&*+.^_|~-]+)['"]\]$`)

type loonReader struct {
	words            []string
	side             string
	capture, pattern string
	groupCount       int
}

func (p *loonReader) next() string {
	if len(p.words) == 0 {
		return ""
	}
	v := p.words[0]
	p.words = p.words[1:]
	return v
}

func (p *loonReader) take(text string) bool {
	if len(p.words) == 0 || p.words[0] != text {
		return false
	}
	p.next()
	return true
}

// Normalize AND/OR into bounded alternatives. Never drop just one unsupported
// condition: an incomplete guard could apply the rule to unrelated traffic.
func (p *loonReader) expression(depth int) [][]rewrite.RawMatch {
	if depth > 16 {
		return nil
	}
	var result [][]rewrite.RawMatch
	for {
		branch := [][]rewrite.RawMatch{{}}
		for {
			var right [][]rewrite.RawMatch
			if p.take("(") {
				right = p.expression(depth + 1)
				if !p.take(")") {
					return nil
				}
			} else {
				term, ok := p.comparison()
				if !ok {
					return nil
				}
				right = [][]rewrite.RawMatch{{term}}
			}
			if len(right) == 0 || len(branch)*len(right)+len(result) > 16 {
				return nil
			}
			var product [][]rewrite.RawMatch
			for _, a := range branch {
				for _, b := range right {
					product = append(product, append(a[:len(a):len(a)], b...))
				}
			}
			branch = product
			if !p.take("&&") {
				break
			}
		}
		result = append(result, branch...)
		if !p.take("||") {
			break
		}
	}
	count := 0
	for _, group := range result {
		count += len(group)
	}
	if count > 64 {
		return nil
	}
	return result
}

func loonPattern(token string) string {
	if strings.HasPrefix(token, "/") {
		end := strings.LastIndexByte(token, '/')
		if end < 1 {
			return ""
		}
		pattern := strings.ReplaceAll(token[1:end], `\/`, "/")
		if flags := token[end+1:]; flags != "" {
			pattern = "(?" + flags + ")" + pattern
		}
		return pattern
	}
	return unquoteModule(token)
}

func (p *loonReader) comparison() (rewrite.RawMatch, bool) {
	var term rewrite.RawMatch
	left, op, right := p.next(), p.next(), p.next()
	if !strings.HasPrefix(left, "${") || right == "" {
		return term, false
	}
	term.Field = left[2 : len(left)-1]
	if strings.HasPrefix(term.Field, "response.") && p.side != "response" {
		return term, false
	}
	switch term.Field {
	case "url", "request.method", "response.status":
	default:
		parts := loonHeader.FindStringSubmatch(term.Field)
		if parts == nil {
			return term, false
		}
		term.Field, term.Header = parts[1]+".header", parts[2]
	}
	switch op {
	case "==":
		if right == "null" && term.Header != "" {
			term.Missing = true
			return term, true
		}
		if right[0] != '"' && right[0] != '\'' {
			status, err := strconv.Atoi(right)
			if err != nil || status < 100 || status > 599 || term.Field != "response.status" {
				return term, false
			}
		}
		term.Pattern = `\A` + regexp.QuoteMeta(unquoteModule(right)) + `\z`
	case "~=":
		if right[0] != '/' && right[0] != '"' && right[0] != '\'' {
			return term, false
		}
		term.Pattern = loonPattern(right)
	default:
		return term, false
	}
	if len(term.Pattern) == 0 || len(term.Pattern) > 4096 {
		return term, false
	}
	re, err := rewrite.CompileRulePattern(term.Pattern)
	if err == nil && p.take("as") {
		if op != "~=" || term.Field != "url" || p.capture != "" {
			return term, false
		}
		p.capture = p.next()
		if !loonCaptureName.MatchString(p.capture) {
			return term, false
		}
		p.pattern = term.Pattern
		p.groupCount = len(re.GetGroupNumbers())
	}
	return term, err == nil
}

func (m *moduleImporter) typedArgument(text string) (string, bool) {
	fields := map[string]any{}
	for _, token := range strings.Split(text[1:len(text)-1], ",") {
		ref := strings.TrimSpace(token)
		if !strings.HasPrefix(ref, "${") || !strings.HasSuffix(ref, "}") {
			return "", false
		}
		key := ref[2 : len(ref)-1]
		value, found := m.values[key]
		if _, seen := fields[key]; !found || seen || len(fields) >= 64 {
			return "", false
		}
		switch m.types[key] {
		case "boolean":
			fields[key] = value == "true"
		case "number":
			number, err := strconv.ParseFloat(value, 64)
			if err != nil {
				return "", false
			}
			fields[key] = number
		default:
			fields[key] = value
		}
	}
	data, err := json.Marshal(fields)
	return string(data), err == nil && len(data) <= 32<<10
}

func (p *loonReader) template(text string) (string, bool) {
	ok := true
	result := loonReference.ReplaceAllStringFunc(text, func(ref string) string {
		name, index, _ := strings.Cut(ref[2:len(ref)-1], ".")
		n, err := strconv.Atoi(index)
		if p.capture == "" || name != p.capture || err != nil || n < 0 || n >= p.groupCount || n > 99 {
			ok = false
			return ""
		}
		return "${" + strconv.Itoa(n) + "}"
	})
	return result, ok
}

func (p *loonReader) call() (string, []string, bool) {
	name := p.next()
	if !p.take("(") {
		return name, nil, name == "reject"
	}
	var args []string
	if p.take(")") {
		return name, nil, true
	}
	for {
		word := p.next()
		if word == "" || word == ")" || word == "," || len(args) >= 64 {
			return "", nil, false
		}
		args = append(args, word)
		if p.take(")") {
			return name, args, true
		}
		if !p.take(",") {
			return "", nil, false
		}
	}
}

func tokenizeLoonCondition(line string, values map[string]string) ([]string, bool) {
	if len(line) > 16<<10 {
		return nil, false
	}
	var words []string
	for line = strings.TrimSpace(line); line != ""; line = strings.TrimSpace(line) {
		token := loonTerm.FindString(line)
		if token == "" || len(words) >= 256 {
			return nil, false
		}
		line = line[len(token):]
		if strings.HasPrefix(token, "${") {
			if value, found := values[token[2:len(token)-1]]; found {
				data, _ := json.Marshal(value)
				token = string(data)
			}
		}
		words = append(words, token)
	}
	return words, true
}

func (m *moduleImporter) conditionalLine(line string, script bool) {
	ok := false
	start := len(m.tls.Rules)
	defer func() {
		if !ok {
			m.tls.Rules = m.tls.Rules[:start]
			m.warn("unsupported Loon condition or action")
		}
	}()
	prefix := loonIf.FindStringSubmatch(line)
	app := prefix == nil
	if app {
		prefix = loonThen.FindStringSubmatch(line)
		if prefix == nil {
			return
		}
	}
	words, valid := tokenizeLoonCondition(line[len(prefix[0]):], m.values)
	if !valid {
		return
	}
	p := loonReader{side: strings.ToLower(prefix[1]), words: words}
	var groups [][]rewrite.RawMatch
	if !app {
		groups = p.expression(0)
		if len(groups) == 0 || !p.take("then") || (p.capture != "" && (len(groups) > 1 || script)) {
			return
		}
	}
	weight := 0
	for _, group := range groups {
		for _, term := range group {
			weight += len(term.Pattern) + len(term.Header) + 64
		}
	}
	if weight > 32<<10 {
		return
	}
	pattern := ".*"
	if p.capture != "" {
		pattern = p.pattern
	} else if len(groups) == 1 {
		for _, term := range groups[0] {
			if term.Field == "url" {
				pattern = term.Pattern
				break
			}
		}
	}
	var edits []string
	for {
		name, args, good := p.call()
		if !good {
			return
		}
		if script {
			if !m.conditionalScript(&p, app, prefix[1], pattern, name, args) {
				return
			}
			break
		}
		if !m.conditionalRewrite(&p, pattern, name, args, &edits) {
			return
		}
		if !p.take("|") {
			break
		}
	}
	if len(p.words) != 0 {
		return
	}
	if len(edits) > 0 {
		filter := strings.Join(edits, " | ")
		if len(filter) > 8<<10 {
			return
		}
		m.jsonRule(pattern, p.side+"-json", []string{filter})
	}
	m.size += weight * (len(m.tls.Rules) - start)
	if m.size > 4<<20 {
		return
	}
	for _, rule := range m.tls.Rules[start:] {
		if value, valid := rule["new"].(string); valid && strings.Contains(value, "${") {
			action := rule["action"]
			if action != "302" && action != "307" && action != "transparent" && rule["operation"] != "add" && rule["operation"] != "set" {
				return
			}
			target, good := p.template(value)
			if !good {
				return
			}
			rule["new"] = target
			rule["url-template"] = true
		}
		rule["when-any"] = groups
	}
	ok = true
}

func (m *moduleImporter) conditionalScript(p *loonReader, app bool, rawPrefix, pattern, name string, args []string) bool {
	if name != "script" || len(args) < 1 || len(args) > 2 {
		return false
	}
	opts := map[string]string{"script-path": unquoteModule(args[0]), "type": "http-" + p.side, "pattern": pattern}
	if app {
		opts["type"] = p.side
		if strings.HasPrefix(p.side, "cron") {
			opts["type"] = "cron"
			opts["cronexp"] = unquoteModule(strings.TrimSpace(rawPrefix[4:]))
		}
	}
	if len(args) == 2 {
		if strings.HasPrefix(args[1], "{") {
			data, valid := m.typedArgument(args[1])
			if !valid {
				return false
			}
			opts["argument"] = data
			opts["__typed-argument"] = "true"
		} else {
			opts["argument"] = unquoteModule(args[1])
		}
	}
	if p.take("with") {
		for {
			key := p.next()
			if !p.take("=") {
				return false
			}
			value := unquoteModule(p.next())
			if value == "" {
				return false
			}
			switch key {
			case "tag":
				opts["tag"] = value
			case "binary_body_mode":
				opts["binary-mode"] = value
			case "enable":
				opts["enabled"] = value
			case "timeout", "requires_body", "debug", "img_url":
			default:
				return false
			}
			if !p.take(",") {
				break
			}
		}
	}
	if len(p.words) != 0 {
		return false
	}
	m.addScript(opts["tag"], opts, "")
	return true
}

func (m *moduleImporter) conditionalRewrite(p *loonReader, pattern, name string, args []string, edits *[]string) bool {
	verb, sideAction := strings.CutPrefix(name, p.side+".")
	if sideAction && strings.HasPrefix(verb, "json.") && verb != "json.jq" && verb != "json.jq_file" {
		edit := moduleJSONEdit("body-"+strings.ReplaceAll(verb, ".", "-"), args)
		if edit == "" {
			return false
		}
		*edits = append(*edits, edit)
		return true
	}
	if len(*edits) > 0 {
		return false
	}
	header := sideAction && strings.HasPrefix(verb, "header.")
	if !header && len(p.words) != 0 {
		return false
	}
	for i, arg := range args {
		args[i] = loonPattern(arg)
	}
	rule := map[string]any{"url": pattern}
	switch {
	case header:
		op := strings.TrimPrefix(verb, "header.")
		if op == "replace" {
			op = "replace-regex"
		}
		before := len(m.tls.Rules)
		m.headerOperations(pattern, p.side, "header-"+op, args)
		if before == len(m.tls.Rules) {
			return false
		}
	case sideAction && verb == "body.replace" && len(args) == 2:
		rule["action"], rule["old"], rule["new"] = p.side+"-body", args[0], args[1]
	case sideAction && (verb == "json.jq" || verb == "json.jq_file") && len(args) == 1:
		if verb == "json.jq_file" {
			args[0] = "jq-path=" + args[0]
		}
		m.jsonRule(pattern, p.side+"-json", args)
	case p.side != "request":
		return false
	case name == "reject" && len(args) == 0:
		rule["action"] = "reject-drop"
	case name == "reject" && len(args) <= 2:
		body := ""
		if len(args) == 2 {
			body = args[1]
		}
		m.localAnswer(pattern, []byte(body), args[0], nil)
	case (name == "reject_array" || name == "reject_dict" || name == "reject_img") && len(args) == 1 && args[0] == "200":
		rule["action"] = strings.ReplaceAll(name, "_", "-")
	case name == "redirect" && len(args) == 2 && (args[0] == "302" || args[0] == "307"):
		rule["action"], rule["new"] = args[0], args[1]
	case name == "url.replace" && len(args) == 1:
		rule["action"], rule["new"] = "transparent", args[0]
	default:
		return false
	}
	if rule["action"] != nil {
		m.tls.Rules = append(m.tls.Rules, rule)
	}
	return true
}
