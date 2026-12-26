package libmihomo

import (
	"encoding/base64"
	"encoding/json"
	"fmt"
	"slices"
	"strings"

	"go.yaml.in/yaml/v3"
)

type stashScriptProvider struct {
	URL     string
	Payload string
}

// Iterate the original sequence and mapping nodes to preserve rule order and
// report skipped entries with their original source lines.
func (m *moduleImporter) stash(source string) {
	m.out.Format = "Stash"
	doc, err := parseEditorDocument(source)
	if err != nil || doc.root == nil {
		m.err = fmt.Errorf("invalid Stash module YAML")
		return
	}
	root, err := editorPairs(doc.root, "module")
	if err != nil {
		m.err = err
		return
	}
	for i := 0; i < len(doc.root.Content); i += 2 {
		key, value := doc.root.Content[i], doc.root.Content[i+1]
		m.line = key.Line
		switch key.Value {
		case "name":
			m.out.Name = value.Value
		case "desc", "description":
			m.out.Description = value.Value
		case "arguments":
			m.stashArguments(value)
		case "script-providers", "http", "cron", "tiles", "author", "icon", "version", "homepage", "manual", "category", "date", "openUrl", "hosts", "rules", "raw-url", "tg-channel", "arguments-version":
		default:
			m.warn("unsupported Stash section")
		}
	}
	var argument string
	if len(m.out.Parameters) > 0 {
		m.stashArgs = make(map[string]any, len(m.out.Parameters))
		for _, p := range m.out.Parameters {
			if p.Kind == "toggle" {
				m.stashArgs[p.Key] = m.values[p.Key] == "true"
			} else {
				m.stashArgs[p.Key] = m.values[p.Key]
			}
		}
		if version := root["arguments-version"].value; version != nil && version.Value == "1" {
			b, _ := json.Marshal(m.stashArgs)
			argument = string(b)
		}
	}
	m.stashRouting(root)
	var providers map[string]stashScriptProvider
	if v := root["script-providers"].value; v != nil {
		if err := v.Decode(&providers); err != nil {
			m.err = fmt.Errorf("invalid Stash script providers")
			return
		}
	}
	for _, section := range []string{"http", "cron"} {
		if group := root[section].value; group != nil {
			m.stashSection(section, group, providers, argument)
			if m.err != nil {
				return
			}
		}
	}
	if tiles := root["tiles"].value; tiles != nil {
		m.stashTiles(tiles, providers, argument)
	}
}

func (m *moduleImporter) stashTiles(value *yaml.Node, providers map[string]stashScriptProvider, argument string) {
	if value.Kind != yaml.SequenceNode {
		m.warn("unsupported Stash tiles")
		return
	}
	for _, node := range value.Content {
		if m.err != nil {
			return
		}
		m.line = node.Line
		if len(m.out.Panels) >= 32 {
			m.err = fmt.Errorf("module exceeds 32 panels")
			return
		}
		var tile struct {
			Name            string `yaml:"name"`
			Title           string `yaml:"title"`
			Content         string `yaml:"content"`
			Icon            string `yaml:"icon"`
			IconColor       string `yaml:"icon-color"`
			BackgroundColor string `yaml:"backgroundColor"`
			BackgroundDash  string `yaml:"background-color"`
			Interval        int    `yaml:"interval"`
			Argument        string `yaml:"argument"`
		}
		if node.Decode(&tile) != nil {
			m.warn("invalid Stash tile")
			continue
		}
		name := strings.TrimSpace(m.fill(tile.Name))
		title := m.fill(tile.Title)
		content := m.fill(tile.Content)
		icon := m.fill(tile.Icon)
		color := m.fill(tile.IconColor)
		if color == "" {
			color = m.fill(tile.BackgroundColor)
		}
		if color == "" {
			color = m.fill(tile.BackgroundDash)
		}
		provider, hasProvider := providers[name]
		hasScript := hasProvider && (strings.TrimSpace(provider.URL) != "" || provider.Payload != "")
		if name == "" || (title == "" && content == "" && !hasScript) {
			m.warn("invalid Stash tile")
			continue
		}
		panel := modulePanel{
			Name:      name,
			Title:     title,
			Content:   strings.ReplaceAll(content, `\n`, "\n"),
			Icon:      icon,
			IconColor: color,
			Interval:  tile.Interval,
		}
		if hasScript {
			panel.Job = name
			opts := map[string]string{
				"type":        "generic",
				"script-path": m.fill(provider.URL),
				"argument":    m.fill(tile.Argument),
			}
			if argument != "" && opts["argument"] == "" {
				opts["argument"] = argument
				opts["__typed-argument"] = "true"
			}
			m.addPanelScript(name, opts, provider.Payload)
		}
		m.out.Panels = append(m.out.Panels, panel)
	}
}

func (m *moduleImporter) stashArguments(value *yaml.Node) {
	if value.Kind != yaml.MappingNode {
		m.warn("unsupported Stash arguments")
		return
	}
	for j := 0; j < len(value.Content); j += 2 {
		name, def := value.Content[j], value.Content[j+1]
		m.line = name.Line
		if def.Kind == yaml.ScalarNode {
			m.parameter(moduleParameter{Key: name.Value, Default: def.Value})
			continue
		}
		if def.Kind != yaml.MappingNode {
			m.warn("unsupported Stash argument")
			continue
		}
		var spec struct {
			Type, Title, Default string
			Values               []string
			Options              []struct{ Value *string }
		}
		if def.Decode(&spec) != nil {
			m.warn("invalid Stash argument")
			continue
		}
		p := moduleParameter{Key: name.Value, Title: spec.Title, Default: spec.Default}
		switch spec.Type {
		case "switch":
			p.Kind = "toggle"
			if p.Default == "" {
				p.Default = "false"
			}
		case "input", "text", "string":
			p.Kind = "text"
		case "select":
			for _, option := range spec.Options {
				if option.Value != nil && !slices.Contains(spec.Values, *option.Value) {
					spec.Values = append(spec.Values, *option.Value)
				}
			}
			if len(spec.Values) == 0 {
				m.warn("empty Stash argument choices")
				continue
			}
			p.Kind, p.Choices = "choice", spec.Values
			if p.Default == "" {
				p.Default = spec.Values[0]
			}
		default:
			m.warn("unsupported Stash argument")
			continue
		}
		m.parameter(p)
	}
}

func (m *moduleImporter) stashRouting(root map[string]editorPair) {
	for _, section := range []string{"rules", "hosts"} {
		value := root[section].value
		if value == nil {
			continue
		}
		m.line = value.Line
		switch {
		case section == "rules" && value.Kind == yaml.SequenceNode:
			for _, n := range value.Content {
				m.line = n.Line
				m.routeRule(m.fill(n.Value), n.Value)
			}
		case section == "hosts" && value.Kind == yaml.MappingNode:
			for j := 0; j < len(value.Content); j += 2 {
				key, target := value.Content[j], value.Content[j+1]
				m.line = key.Line
				if target.Kind != yaml.ScalarNode {
					m.warn("unsupported Stash hosts entry")
					continue
				}
				m.routeHost(m.fill(key.Value), m.fill(target.Value))
			}
		default:
			m.warn("unsupported Stash routing section")
		}
	}
}

func (m *moduleImporter) stashSection(section string, group *yaml.Node, providers map[string]stashScriptProvider, argument string) {
	if group.Kind != yaml.MappingNode {
		m.err = fmt.Errorf("expected a Stash %s mapping", section)
		return
	}
	for i := 0; i < len(group.Content); i += 2 {
		key, list := group.Content[i], group.Content[i+1]
		m.line = key.Line
		if list.Kind != yaml.SequenceNode || section == "cron" && key.Value != "script" {
			m.warn("unsupported Stash setting")
			continue
		}
		for _, node := range list.Content {
			if m.err != nil {
				return
			}
			m.line = node.Line
			switch key.Value {
			case "mitm", "force-http-engine":
				m.hosts(m.fill(node.Value), key.Value == "force-http-engine")
			case "header-rewrite":
				m.stashHeader(m.fill(node.Value))
			case "url-rewrite", "rewrite", "body-rewrite":
				m.rewriteLine(m.fill(node.Value), key.Value == "body-rewrite")
			case "script":
				m.stashScript(section, node, providers, argument)
			case "mock":
				m.stashMock(node)
			default:
				m.warn("unsupported Stash setting")
			}
		}
	}
}

func (m *moduleImporter) stashScript(section string, node *yaml.Node, providers map[string]stashScriptProvider, argument string) {
	var opts map[string]string
	if node.Decode(&opts) != nil || opts == nil {
		m.warn("invalid Stash script")
		return
	}
	for k, v := range opts {
		opts[k] = m.fill(v)
	}
	name := opts["name"]
	provider := providers[name]
	opts["script-path"] = m.fill(provider.URL)
	if argument != "" && opts["argument"] == "" {
		opts["argument"] = argument
		opts["__typed-argument"] = "true"
	}
	if section == "cron" {
		opts["type"] = "cron"
		opts["cronexp"] = opts["cron"]
	} else {
		opts["type"] = "http-" + opts["type"]
		opts["pattern"] = opts["match"]
	}
	m.addScript(name, opts, provider.Payload)
}

func (m *moduleImporter) stashMock(node *yaml.Node) {
	var mock struct {
		Match, Text, Body, Base64 string
		Code                      string `yaml:"status-code"`
		Headers                   map[string]string
	}
	if node.Decode(&mock) != nil || (mock.Base64 != "" && (mock.Text != "" || mock.Body != "")) {
		m.warn("unsupported Stash mock")
		return
	}
	if mock.Text == "" {
		mock.Text = mock.Body
	}
	for k, v := range mock.Headers {
		mock.Headers[k] = m.fill(v)
	}
	body := []byte(m.fill(mock.Text))
	if mock.Base64 != "" {
		data, err := base64.StdEncoding.DecodeString(m.fill(mock.Base64))
		if err != nil {
			m.warn("invalid Stash mock Base64")
			return
		}
		body = data
	}
	m.localAnswer(m.fill(mock.Match), body, m.fill(mock.Code), mock.Headers)
}

// In Stash, response-del and request-replace denote header operations only
// under http.header-rewrite. Other sections may use similar body verbs.
func (m *moduleImporter) stashHeader(line string) {
	parts := moduleTokens(line, ' ')
	if len(parts) >= 3 {
		phase, op, _ := strings.Cut(strings.ToLower(parts[1]), "-")
		if phase == "request" || phase == "response" {
			switch op {
			case "del", "delete", "add", "set", "replace", "replace-regex":
				for i := 2; i < len(parts); i++ {
					parts[i] = unquoteModule(parts[i])
				}
				m.headerOperations(unquoteModule(parts[0]), phase, op, parts[2:])
				return
			}
		}
	}
	m.rewriteLine(line, false)
}
