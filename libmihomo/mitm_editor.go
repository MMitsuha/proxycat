// The editor projects a small subset of the profile into the native form. Keep
// the YAML syntax tree for source locations; encoding the tree back to YAML
// would rewrite comments, scalar styles and unrelated parts of the profile.
package libmihomo

import (
	"encoding/json"
	"fmt"
	"io"
	"strings"

	C "github.com/metacubex/mihomo/constant"
	"go.yaml.in/yaml/v3"
)

var mitmEditorKeys = []string{"enable", "domain", "ports", "encrypted-sni-policy", "rules"}

type editorRule struct {
	NetworkHosts []string `json:"network-hosts,omitempty" yaml:"network-hosts,omitempty"`
	Author       string   `json:"author,omitempty" yaml:"author,omitempty"`
	Enabled      *bool    `json:"enabled,omitempty" yaml:"enabled,omitempty"`
	Description  string   `json:"description,omitempty" yaml:"description,omitempty"`
	URL          string   `json:"url" yaml:"url"`
	Action       string   `json:"action" yaml:"action"`
	Old          string   `json:"old,omitempty" yaml:"old,omitempty"`
	New          string   `json:"new,omitempty" yaml:"new,omitempty"`
	Script       string   `json:"script,omitempty" yaml:"script,omitempty"`
}

type editorConfig struct {
	Present             bool         `json:"present"`
	Enable              bool         `json:"enable"`
	Domain              []string     `json:"domain"`
	Ports               []uint16     `json:"ports"`
	Policy              string       `json:"encrypted-sni-policy"`
	Rules               []editorRule `json:"rules"`
	UnrepresentedRules  int          `json:"unrepresentedRules"`
	RulesReadOnlyReason string       `json:"rulesReadOnlyReason,omitempty"`
}

type editorPair struct{ key, value *yaml.Node }

type editorDocument struct {
	root   *yaml.Node
	mitm   editorPair
	fields map[string]editorPair
}

func editorError(path string, node *yaml.Node, reason string) error {
	line := 1
	if node != nil {
		line = node.Line
	}
	return fmt.Errorf("%s (line %d): %s", path, line, reason)
}

// Mapping keys may inherit values through a merge or alias. A local patch
// must not silently create an override or change a shared anchor.
func editorPairs(mapping *yaml.Node, path string) (map[string]editorPair, error) {
	pairs := make(map[string]editorPair)
	for i := 0; i < len(mapping.Content); i += 2 {
		key := mapping.Content[i]
		if key.Kind != yaml.ScalarNode || key.ShortTag() != "!!str" {
			return nil, editorError(path, key, "use the YAML editor for merged or complex keys")
		}
		if _, duplicate := pairs[key.Value]; duplicate {
			return nil, editorError(path+"."+key.Value, key, "duplicate YAML key")
		}
		pairs[key.Value] = editorPair{key, mapping.Content[i+1]}
	}
	return pairs, nil
}

func parseEditorDocument(source string) (editorDocument, error) {
	var d editorDocument
	reader := yaml.NewDecoder(strings.NewReader(source))
	var doc yaml.Node
	if err := reader.Decode(&doc); err == io.EOF {
		return d, nil
	} else if err != nil {
		return d, err
	}
	var extra yaml.Node
	if err := reader.Decode(&extra); err == nil {
		return d, editorError("profile", &extra, "multiple YAML documents")
	} else if err != io.EOF {
		return d, err
	}
	d.root = doc.Content[0]
	if d.root.Kind == yaml.ScalarNode && d.root.ShortTag() == "!!null" && d.root.Value == "" {
		d.root = nil
		return d, nil
	}
	if d.root.Kind != yaml.MappingNode {
		return d, editorError("profile", d.root, "expected a YAML mapping")
	}
	rootFields, err := editorPairs(d.root, "profile")
	if err != nil {
		return d, err
	}
	d.mitm = rootFields["mitm"]
	if d.mitm.key == nil {
		return d, nil
	}
	v := d.mitm.value
	if v.Kind == yaml.ScalarNode && v.ShortTag() == "!!null" && v.Value == "" {
		return d, nil
	}
	if v.Kind != yaml.MappingNode {
		return d, editorError("mitm", v, "expected a YAML mapping; use the YAML editor for aliases")
	}
	d.fields, err = editorPairs(v, "mitm")
	return d, err
}

// ReadMitmEditorConfig returns the form fields and the number of rule rows
// the form cannot represent. Absent blocks use the new-profile port defaults.
func ReadMitmEditorConfig(source string) ([]byte, error) {
	d, err := openEditorSource(source)
	if err != nil {
		return nil, err
	}
	cfg := editorConfig{Present: d.mitm.key != nil, Domain: []string{}, Ports: []uint16{}, Policy: "skip", Rules: []editorRule{}}
	if !cfg.Present {
		cfg.Ports = []uint16{80, 443}
	}
	for _, name := range mitmEditorKeys {
		v := d.fields[name].value
		if v == nil {
			continue
		}
		if err := cfg.readField(name, v, false); err != nil {
			return nil, err
		}
	}
	if _, err := d.fieldSpan("rules"); err != nil {
		cfg.RulesReadOnlyReason = err.Error()
	}
	return json.Marshal(cfg)
}

func (cfg *editorConfig) readField(name string, v *yaml.Node, strict bool) error {
	if v.ShortTag() == "!!null" {
		return editorError("mitm."+name, v, "use the YAML editor for null values")
	}
	if name == "ports" || name == "domain" {
		if v.Kind != yaml.SequenceNode {
			return editorError("mitm."+name, v, "expected a list")
		}
		for _, item := range v.Content {
			if item.ShortTag() == "!!null" {
				return editorError("mitm."+name, item, "use the YAML editor for null items")
			}
		}
	}
	var err error
	switch name {
	case "enable":
		err = v.Decode(&cfg.Enable)
	case "domain":
		err = v.Decode(&cfg.Domain)
	case "ports":
		err = v.Decode(&cfg.Ports)
	case "encrypted-sni-policy":
		err = v.Decode(&cfg.Policy)
		if _, ok := C.MitmEncryptedSNIPolicyMapping[cfg.Policy]; !ok {
			err = fmt.Errorf("unknown encrypted SNI policy")
		}
	case "rules":
		if v.Kind != yaml.SequenceNode {
			return editorError("mitm.rules", v, "expected a list of rules")
		}
		for _, item := range v.Content {
			rule, e := projectEditorRule(item)
			if e != nil {
				if strict {
					return e
				}
				cfg.UnrepresentedRules++
				continue
			}
			cfg.Rules = append(cfg.Rules, rule)
		}
	}
	if err != nil {
		return editorError("mitm."+name, v, err.Error())
	}
	return nil
}

func projectEditorRule(n *yaml.Node) (editorRule, error) {
	var rule editorRule
	const path = "mitm.rules"
	if n.Kind != yaml.MappingNode {
		return rule, editorError(path, n, "use YAML to edit this rule")
	}
	fields, err := editorPairs(n, path)
	if err != nil {
		return rule, err
	}
	rule.Action = "reject"
	for name, p := range fields {
		if name == "network-hosts" {
			if p.value.Kind != yaml.SequenceNode {
				return rule, editorError(path+"."+name, p.value, "expected a list of hosts")
			}
			for _, host := range p.value.Content {
				if host.Kind != yaml.ScalarNode || host.ShortTag() != "!!str" {
					return rule, editorError(path+"."+name, host, "expected a hostname string")
				}
				rule.NetworkHosts = append(rule.NetworkHosts, host.Value)
			}
			continue
		}
		if p.value.Kind != yaml.ScalarNode || p.value.ShortTag() == "!!null" {
			return rule, editorError(path+"."+name, p.value, "expected a scalar rule value")
		}
		switch name {
		case "author", "description":
			if p.value.ShortTag() != "!!str" {
				return rule, editorError(path+"."+name, p.value, "expected a string")
			}
			if name == "author" {
				rule.Author = p.value.Value
			} else {
				rule.Description = p.value.Value
			}
		case "enabled":
			if p.value.ShortTag() != "!!bool" {
				return rule, editorError(path+".enabled", p.value, "expected a boolean")
			}
			if err := p.value.Decode(&rule.Enabled); err != nil {
				return rule, editorError(path+".enabled", p.value, err.Error())
			}
		case "url":
			rule.URL = p.value.Value
		case "action":
			rule.Action = p.value.Value
		case "old":
			rule.Old = p.value.Value
		case "new":
			rule.New = p.value.Value
		case "script":
			rule.Script = p.value.Value
		default:
			return rule, editorError(path+"."+name, p.key, "this rule field needs the YAML editor")
		}
	}
	action, known := C.RewriteTypeMapping[rule.Action]
	if !known || action > C.MitmRequestJSBinary || strings.TrimSpace(rule.URL) == "" {
		return rule, editorError(path, n, "this URL or action needs the YAML editor")
	}
	scriptAction := action == C.MitmRequestJS || action == C.MitmRequestJSBinary || action == C.MitmResponseJS || action == C.MitmResponseJSBinary
	if hosts := fields["network-hosts"]; hosts.key != nil && !scriptAction {
		return rule, editorError(path+".network-hosts", hosts.key, "use YAML to preserve network hosts on this action")
	}
	if script := fields["script"]; script.key != nil && !scriptAction {
		return rule, editorError(path+".script", script.key, "use YAML to preserve the script on this action")
	}
	if old := fields["old"]; old.key != nil && (rule.Old == "" || action < C.MitmRequestHeader || scriptAction) {
		return rule, editorError(path+".old", old.key, "use YAML to preserve the explicit pattern")
	}
	if replacement := fields["new"]; replacement.key != nil && (action < C.Mitm302 || scriptAction) {
		return rule, editorError(path+".new", replacement.key, "use YAML to preserve the explicit replacement")
	}
	return rule, nil
}
