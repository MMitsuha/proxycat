package libmihomo

import (
	"encoding/json"
	"errors"
	"io"
	"strings"
	"unicode"

	"github.com/metacubex/mihomo/rules/common"
	"go.yaml.in/yaml/v3"
)

var errRuleLocation = errors.New("rule changed or cannot be edited safely")

func ruleSequences(profile string) (*yaml.Node, map[string]*yaml.Node, error) {
	reader := yaml.NewDecoder(strings.NewReader(profile))
	var doc, extra yaml.Node
	if reader.Decode(&doc) != nil || reader.Decode(&extra) != io.EOF || doc.Content[0].Kind != yaml.MappingNode {
		return nil, nil, errRuleLocation
	}
	root := doc.Content[0]
	fields, err := editorPairs(root, "profile")
	if err != nil {
		return nil, nil, errRuleLocation
	}
	sequences := map[string]*yaml.Node{}
	if seq := fields["rules"].value; seq != nil && seq.Kind == yaml.SequenceNode {
		sequences[""] = seq
	}
	if sub := fields["sub-rules"].value; sub != nil && sub.Kind == yaml.MappingNode && sub.Anchor == "" {
		if names, err := editorPairs(sub, "sub-rules"); err == nil {
			for name, pair := range names {
				if name != "" && pair.value.Kind == yaml.SequenceNode {
					sequences[name] = pair.value
				}
			}
		}
	}
	return root, sequences, nil
}

func ruleTestLines(profile string) map[string][]int {
	_, sequences, err := ruleSequences(profile)
	if err != nil {
		return nil
	}
	lines := map[string][]int{}
	for name, seq := range sequences {
		positions := make([]int, len(seq.Content))
		for i, n := range seq.Content {
			positions[i] = n.Line
		}
		lines[name] = positions
	}
	return lines
}

// Require all three coordinates from the test snapshot before navigating or editing.
func locatedRule(profile, scope string, position, line int, text string) (*yaml.Node, *yaml.Node, *yaml.Node, error) {
	root, sequences, err := ruleSequences(profile)
	seq := sequences[scope]
	if err != nil || seq == nil || position < 1 || position > len(seq.Content) {
		return nil, nil, nil, errRuleLocation
	}
	n := seq.Content[position-1]
	if n.Line != line || n.Kind != yaml.ScalarNode || n.Value != text {
		return nil, nil, nil, errRuleLocation
	}
	return root, seq, n, nil
}

// Derive the field index from mihomo's parsed parameters. Logical and regex
// payloads can contain commas, and ordinary rules can have trailing flags.
func ruleTargetSpan(text string) (int, int, bool) {
	kind, _, target, params := common.ParseRulePayload(text, true)
	if kind == "SUB-RULE" || target == "" || (kind == "MATCH" && strings.Count(text, ",") != 1) {
		return 0, 0, false
	}
	end := len(text)
	for range params {
		end = strings.LastIndexByte(text[:end], ',')
	}
	start := strings.LastIndexByte(text[:end], ',') + 1
	field := text[start:end]
	if start == 0 || strings.Trim(field, " ") != target {
		return 0, 0, false
	}
	start += len(field) - len(strings.TrimLeft(field, " "))
	return start, start + len(target), true
}

func safeRuleTarget(target string) bool {
	return target != "" && strings.TrimSpace(target) == target && !strings.ContainsAny(target, ",\u2028\u2029") && strings.IndexFunc(target, unicode.IsControl) < 0
}

// ReadRuleLocation also permits navigation to scalars that need manual editing.
func ReadRuleLocation(profile, scope string, position, line int, text string) ([]byte, error) {
	_, _, _, err := locatedRule(profile, scope, position, line, text)
	if err != nil {
		return nil, err
	}
	result := struct {
		Policy  string   `json:"policy"`
		Choices []string `json:"choices"`
	}{Choices: []string{"DIRECT", "REJECT", "REJECT-DROP", "PASS", "GLOBAL"}}
	if start, end, ok := ruleTargetSpan(text); ok {
		result.Policy = text[start:end]
	}
	startMu.Lock()
	raw, err := decodeMobileProfile([]byte(profile))
	startMu.Unlock()
	if err != nil {
		return nil, err
	}
	for _, entries := range [][]map[string]any{raw.ProxyGroup, raw.Proxy} {
		for _, entry := range entries {
			if name, ok := entry["name"].(string); ok && safeRuleTarget(name) {
				result.Choices = append(result.Choices, name)
			}
		}
	}
	return json.Marshal(result)
}

// PatchRulePolicy splices only the target bytes. Never serialize the profile.
// Reject escaped or folded source if its bytes do not match the decoded scalar.
func PatchRulePolicy(profile, scope string, position, line int, text, target string) (string, error) {
	root, seq, n, err := locatedRule(profile, scope, position, line, text)
	if err != nil || !safeRuleTarget(target) || root.Anchor != "" || seq.Anchor != "" || n.Anchor != "" || n.ShortTag() != "!!str" {
		return "", errRuleLocation
	}
	start, end, ok := ruleTargetSpan(text)
	if !ok || strings.ContainsAny(text, "\r\n\u0085\u2028\u2029") {
		return "", errRuleLocation
	}
	lines := strings.SplitAfter(profile, "\n")
	if line > len(lines) {
		return "", errRuleLocation
	}
	offset := 0
	for _, s := range lines[:line-1] {
		offset += len(s)
	}
	row := []rune(lines[line-1])
	if n.Column < 1 || n.Column > len(row) {
		return "", errRuleLocation
	}
	offset += len(string(row[:n.Column-1]))
	replacement := target
	switch n.Style {
	case 0:
	case yaml.SingleQuotedStyle:
		offset++
		replacement = strings.ReplaceAll(target, "'", "''")
	case yaml.DoubleQuotedStyle:
		offset++
		replacement = strings.NewReplacer("\\", "\\\\", "\"", "\\\"").Replace(target)
	default:
		return "", errRuleLocation
	}
	if offset > len(profile) || !strings.HasPrefix(profile[offset:], text) {
		return "", errRuleLocation
	}
	patched := profile[:offset+start] + replacement + profile[offset+end:]
	n.Value = text[:start] + target + text[end:]
	updated, _, err := ruleSequences(patched)
	if err != nil || !sameEditorNode(root, updated) {
		return "", errRuleLocation
	}
	return patched, nil
}
