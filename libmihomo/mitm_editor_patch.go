package libmihomo

import (
	"bytes"
	"encoding/json"
	"fmt"
	"slices"
	"sort"
	"strings"

	"go.yaml.in/yaml/v3"
)

type editorSource struct {
	editorDocument
	lines   []string // including each original terminator
	newline string
}

func openEditorSource(s string) (editorSource, error) {
	d, err := parseEditorDocument(s)
	e := editorSource{editorDocument: d, lines: strings.SplitAfter(s, "\n"), newline: "\n"}
	if err != nil {
		return e, err
	}
	if len(e.lines) > 0 && e.lines[len(e.lines)-1] == "" {
		e.lines = e.lines[:len(e.lines)-1]
	}
	if len(e.lines) > 0 && strings.HasSuffix(e.lines[0], "\r\n") {
		e.newline = "\r\n"
	}
	for i, line := range e.lines {
		if strings.ContainsAny(strings.TrimSuffix(line, "\r\n"), "\r\u0085\u2028\u2029") {
			return e, fmt.Errorf("profile (line %d): use the YAML editor for this line ending", i+1)
		}
	}
	for _, n := range []*yaml.Node{d.root, d.mitm.key, d.mitm.value} {
		if n != nil && (n.Style&(yaml.FlowStyle|yaml.TaggedStyle) != 0 || n.Anchor != "") {
			return e, editorError("mitm", n, "use the YAML editor for flow, tagged or anchored mappings")
		}
	}
	return e, nil
}

// Only spans consisting entirely of form-owned YAML can be replaced. go-yaml
// gives start locations, so verify the resulting syntax tree after the splice.
func (e editorSource) editableNode(path string, n *yaml.Node, preserveComment bool, blockEnds map[int]int) (int, error) {
	if n.Kind == yaml.AliasNode || n.Anchor != "" || n.Style&(yaml.TaggedStyle|yaml.LiteralStyle|yaml.FoldedStyle) != 0 || (n.LineComment != "" && !preserveComment) {
		return 0, editorError(path, n, "use the YAML editor to preserve comments, anchors or scalar syntax")
	}
	end := n.Line
	for i, child := range n.Content {
		if blockEnds != nil && n.Kind == yaml.MappingNode && i%2 == 1 && child.Anchor == "" && child.LineComment == "" {
			key := n.Content[i-1]
			if (key.Value == "script" && child.Style == yaml.LiteralStyle) ||
				(key.Value == "description" && (child.Style == yaml.FoldedStyle || child.Style == yaml.LiteralStyle)) {
				last := e.blockScalarEnd(key, child)
				blockEnds[child.Line] = last
				end = max(end, last)
				continue
			}
		}
		last, err := e.editableNode(path, child, false, blockEnds)
		if err != nil {
			return 0, err
		}
		end = max(end, last)
	}
	return end, nil
}

// Folded values have fewer decoded line breaks than source lines. Locate the
// body by its YAML indentation, including lines of text that begin with '#'.
func (e editorSource) blockScalarEnd(key, value *yaml.Node) int {
	header := strings.TrimSpace(e.lines[value.Line-1])
	indicators := header[strings.LastIndexAny(header, "|>")+1:]
	indent := 0
	for _, c := range indicators {
		if c >= '1' && c <= '9' {
			indent = key.Column - 1 + int(c-'0')
		}
	}
	end := value.Line
	for i := value.Line; i < len(e.lines); i++ {
		line := strings.TrimRight(e.lines[i], "\r\n")
		body := strings.TrimLeft(line, " ")
		spaces := len(line) - len(body)
		if body == "" {
			if strings.Contains(indicators, "+") || (indent > 0 && spaces > indent) {
				end = i + 1
			}
			continue
		}
		if indent == 0 {
			indent = max(spaces, key.Column)
		}
		if spaces < indent {
			break
		}
		end = i + 1
	}
	return end
}

type editorSpan struct {
	start, end int
	raw        string
	comment    string
}

func (e editorSource) fieldSpan(name string) (editorSpan, error) {
	p := e.fields[name]
	if p.key == nil {
		return editorSpan{}, nil
	}
	path := "mitm." + name
	var cfg editorConfig
	if err := cfg.readField(name, p.value, true); err != nil {
		return editorSpan{}, err
	}
	if _, err := e.editableNode(path, p.key, false, nil); err != nil {
		return editorSpan{}, err
	}
	inlineScalar := p.value.Kind == yaml.ScalarNode && p.key.Line == p.value.Line
	var blockEnds map[int]int
	if name == "rules" {
		blockEnds = make(map[int]int)
	}
	end, err := e.editableNode(path, p.value, inlineScalar, blockEnds)
	if err != nil {
		return editorSpan{}, err
	}
	start := p.key.Line - 1
	if start < 0 || end > len(e.lines) || end <= start {
		return editorSpan{}, editorError(path, p.key, "cannot locate YAML value")
	}
	line := strings.TrimLeft(e.lines[start], " ")
	if !strings.HasPrefix(line, name+":") {
		return editorSpan{}, editorError(path, p.key, "use the YAML editor for complex field keys")
	}
	for line := start; line < end; line++ {
		if strings.HasPrefix(strings.TrimSpace(e.lines[line]), "#") {
			return editorSpan{}, editorError(path, p.key, "use the YAML editor to preserve comments")
		}
		if last, ok := blockEnds[line+1]; ok {
			line = last - 1 // '#' inside the block scalar belongs to the value.
		}
	}
	raw := strings.Join(e.lines[start:end], "")
	// Confirm the complete value is present within the inferred span (e.g.
	// quoted scalars and flow sequences can continue after their last node).
	var standalone yaml.Node
	if err := yaml.Unmarshal([]byte(raw), &standalone); err != nil || len(standalone.Content) != 1 || len(standalone.Content[0].Content) != 2 ||
		!sameEditorNode(standalone.Content[0].Content[1], p.value) {
		return editorSpan{}, editorError(path, p.key, "use the YAML editor for this multiline value")
	}
	raw = strings.TrimSuffix(raw, lineTerminator(raw))
	var comment string
	if inlineScalar && p.value.LineComment != "" {
		head, tail, ok := strings.Cut(raw, p.value.LineComment)
		if !ok || strings.TrimSpace(tail) != "" {
			return editorSpan{}, editorError(path, p.value, "cannot locate inline comment")
		}
		comment = raw[len(strings.TrimRight(head, " \t")):]
	}
	return editorSpan{start, end, raw, comment}, nil
}

// Compare YAML values and their syntax, disregarding locations and comments.
// Alias nodes are identified by name to avoid traversing shared or cyclic nodes.
func sameEditorNode(a, b *yaml.Node) bool {
	if a == nil || b == nil {
		return a == b
	}
	if a.Kind != b.Kind || a.Tag != b.Tag || a.Value != b.Value || a.Anchor != b.Anchor || len(a.Content) != len(b.Content) {
		return false
	}
	for i, n := range a.Content {
		if !sameEditorNode(n, b.Content[i]) {
			return false
		}
	}
	return true
}

func decodeEditorChange(name string, raw json.RawMessage) (any, error) {
	var target any
	switch name {
	case "enable":
		target = new(bool)
	case "domain":
		target = new([]string)
	case "ports":
		target = new([]uint16)
	case "encrypted-sni-policy":
		target = new(string)
	case "rules":
		target = new([]editorRule)
	default:
		return nil, fmt.Errorf("unknown MITM editor field %q", name)
	}
	if string(raw) == "null" {
		return nil, fmt.Errorf("mitm.%s: expected a value", name)
	}
	dec := json.NewDecoder(bytes.NewReader(raw))
	dec.DisallowUnknownFields()
	if err := dec.Decode(target); err != nil {
		return nil, fmt.Errorf("mitm.%s: %w", name, err)
	}
	return target, nil
}

func renderEditorField(name string, raw json.RawMessage, indent int, newline string) (string, error) {
	value, err := decodeEditorChange(name, raw)
	if err != nil {
		return "", err
	}
	var b strings.Builder
	enc := yaml.NewEncoder(&b)
	enc.SetIndent(2)
	var node yaml.Node
	if err = node.Encode(value); err != nil {
		return "", err
	}
	quoteEditorMultiline(&node)
	if err = enc.Encode(map[string]any{name: &node}); err != nil {
		return "", err
	}
	if err = enc.Close(); err != nil {
		return "", err
	}
	lines := strings.Split(strings.TrimSuffix(b.String(), "\n"), "\n")
	for i, line := range lines {
		lines[i] = strings.Repeat(" ", indent) + line
	}
	return strings.Join(lines, newline), nil
}

// Keep multiline form input editable on subsequent saves. Escaped newlines
// have an unambiguous single-line source span.
func quoteEditorMultiline(n *yaml.Node) {
	if n.Kind == yaml.ScalarNode && strings.ContainsAny(n.Value, "\r\n\u0085\u2028\u2029") {
		n.Style = yaml.DoubleQuotedStyle
	}
	for _, child := range n.Content {
		quoteEditorMultiline(child)
	}
}

type editorSplice struct {
	start, end int
	text       string
}

func lineTerminator(line string) string {
	if strings.HasSuffix(line, "\r\n") {
		return "\r\n"
	}
	if strings.HasSuffix(line, "\n") {
		return "\n"
	}
	return ""
}

// PatchMitmEditorConfig applies just the requested fields to the latest
// source. The original source supplies the optimistic concurrency baseline.
func PatchMitmEditorConfig(original, latest string, changes []byte) (string, error) {
	var patch map[string]json.RawMessage
	if err := json.Unmarshal(changes, &patch); err != nil {
		return "", err
	}
	if patch == nil {
		return "", fmt.Errorf("expected MITM field changes")
	}
	if len(patch) == 0 {
		return latest, nil
	}
	base, err := openEditorSource(original)
	if err != nil {
		return "", err
	}
	concurrentEdit := latest != original
	current := base
	if concurrentEdit {
		current, err = openEditorSource(latest)
		if err != nil {
			return "", err
		}
	}
	if (base.mitm.key == nil) != (current.mitm.key == nil) {
		return "", editorError("mitm", current.mitm.key, "block changed since the form was opened")
	}
	for name := range patch {
		if !slices.Contains(mitmEditorKeys, name) {
			return "", fmt.Errorf("unknown MITM editor field %q", name)
		}
	}

	parentIndent := 0
	if current.root != nil {
		parentIndent = current.root.Column - 1
	}
	indent := parentIndent + 2
	if n := current.mitm.value; n != nil && len(n.Content) > 0 {
		indent = n.Content[0].Column - 1
	}
	var splices []editorSplice
	var added []string
	for _, name := range mitmEditorKeys {
		raw, changed := patch[name]
		if !changed {
			continue
		}
		span, err := current.fieldSpan(name)
		if err != nil {
			return "", err
		}
		if concurrentEdit {
			old, err := base.fieldSpan(name)
			if err != nil {
				return "", err
			}
			if old.raw != span.raw {
				n := current.fields[name].key
				if n == nil {
					n = current.mitm.key
				}
				return "", editorError("mitm."+name, n, "field changed since the form was opened")
			}
		}
		field, err := renderEditorField(name, raw, indent, current.newline)
		if err != nil {
			return "", err
		}
		if span.raw == "" {
			added = append(added, field)
			continue
		}
		splices = append(splices, editorSplice{span.start, span.end, field + span.comment + lineTerminator(current.lines[span.end-1])})
	}
	if len(added) > 0 {
		insertion, err := current.insertFields(added, parentIndent)
		if err != nil {
			return "", err
		}
		splices = append(splices, insertion)
	}
	sort.Slice(splices, func(i, j int) bool {
		if splices[i].start == splices[j].start {
			return splices[i].end < splices[j].end
		}
		return splices[i].start < splices[j].start
	})
	var output strings.Builder
	pos := 0
	for _, s := range splices {
		if pos > s.start || s.end > len(current.lines) {
			return "", editorError("mitm", current.mitm.key, "overlapping YAML field locations")
		}
		for _, line := range current.lines[pos:s.start] {
			output.WriteString(line)
		}
		output.WriteString(s.text)
		pos = s.end
	}
	for _, line := range current.lines[pos:] {
		output.WriteString(line)
	}
	result := output.String()
	if err := checkEditorPatch(current.editorDocument, result, patch); err != nil {
		return "", err
	}
	return result, nil
}

func (e editorSource) insertFields(fields []string, parentIndent int) (editorSplice, error) {
	at := len(e.lines)
	text := strings.Join(fields, e.newline) + e.newline
	if key := e.mitm.key; key != nil {
		at = key.Line
		line := strings.TrimSpace(e.lines[at-1])
		line = strings.TrimPrefix(line, "\uFEFF")
		header, _, _ := strings.Cut(line, "#")
		if strings.TrimSpace(header) != "mitm:" {
			return editorSplice{}, editorError("mitm", key, "use the YAML editor for complex mapping headers")
		}
	} else {
		// An explicit document end must stay after the new mapping entry.
		for i, line := range e.lines {
			if strings.HasPrefix(line, "...") && (len(strings.TrimSpace(line)) == 3 || strings.HasPrefix(strings.TrimSpace(line[3:]), "#")) {
				at = i
				break
			}
		}
		text = strings.Repeat(" ", parentIndent) + "mitm:" + e.newline + text
	}
	if at > 0 && lineTerminator(e.lines[at-1]) == "" {
		text = e.newline + text
	}
	return editorSplice{at, at, text}, nil
}

// Check the syntax and value of every unchanged node, and project the edited
// fields back through the same reader used by the form before returning bytes.
func checkEditorPatch(before editorDocument, source string, patch map[string]json.RawMessage) error {
	after, err := parseEditorDocument(source)
	if err != nil {
		return err
	}
	if after.mitm.key == nil {
		return editorError("mitm", after.root, "could not locate patched block")
	}
	checkPairs := func(a, b map[string]editorPair, skip func(string) bool) bool {
		for name, p := range a {
			if !skip(name) && !sameEditorNode(p.value, b[name].value) {
				return false
			}
		}
		for name := range b {
			if !skip(name) && a[name].key == nil {
				return false
			}
		}
		return true
	}
	var rootBefore map[string]editorPair
	if before.root != nil {
		rootBefore, _ = editorPairs(before.root, "profile")
	}
	rootAfter, _ := editorPairs(after.root, "profile")
	if !checkPairs(rootBefore, rootAfter, func(name string) bool { return name == "mitm" }) ||
		!checkPairs(before.fields, after.fields, func(name string) bool { return patch[name] != nil }) {
		return editorError("mitm", after.mitm.key, "cannot preserve adjacent YAML values")
	}
	for name, raw := range patch {
		value, err := decodeEditorChange(name, raw)
		if err != nil {
			return err
		}
		n := after.fields[name].value
		if n == nil {
			return editorError("mitm."+name, after.mitm.key, "could not verify the field edit")
		}
		var expected yaml.Node
		if err := expected.Encode(value); err != nil {
			return err
		}
		if !sameEditorNode(&expected, n) {
			return editorError("mitm."+name, n, "could not verify the field edit")
		}
	}
	return nil
}
