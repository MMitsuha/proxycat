package libmihomo

import (
	"encoding/base64"
	"encoding/json"
	"fmt"

	"go.yaml.in/yaml/v3"
)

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
			if value.Kind != yaml.MappingNode {
				m.warn("unsupported Stash arguments")
				continue
			}
			for j := 0; j < len(value.Content); j += 2 {
				name, def := value.Content[j], value.Content[j+1]
				m.line = name.Line
				if def.Kind == yaml.MappingNode {
					var spec struct {
						Type, Title, Default string
						Values               []string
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
						if len(spec.Values) == 0 {
							m.warn("empty Stash argument choices")
							continue
						}
						p.Kind = "choice"
						p.Choices = spec.Values
						if p.Default == "" {
							p.Default = spec.Values[0]
						}
					default:
						m.warn("unsupported Stash argument")
						continue
					}
					m.parameter(p)
					continue
				}
				if def.Kind != yaml.ScalarNode {
					m.warn("unsupported Stash argument")
					continue
				}
				m.parameter(moduleParameter{Key: name.Value, Default: def.Value})
			}
		case "script-providers", "http", "cron", "author", "icon", "version", "homepage", "category", "date", "openUrl", "hosts", "rules", "raw-url", "tg-channel", "arguments-version":
		default:
			m.warn("unsupported Stash section")
		}
	}
	var argument string
	if version := root["arguments-version"].value; version != nil && version.Value == "1" && len(m.out.Parameters) > 0 {
		values := map[string]any{}
		for _, p := range m.out.Parameters {
			if p.Kind == "toggle" {
				values[p.Key] = m.values[p.Key] == "true"
			} else {
				values[p.Key] = m.values[p.Key]
			}
		}
		b, _ := json.Marshal(values)
		argument = string(b)
	}
	for _, section := range []string{"rules", "hosts"} {
		value := root[section].value
		if value == nil {
			continue
		}
		m.line = value.Line
		if section == "rules" && value.Kind == yaml.SequenceNode {
			for _, n := range value.Content {
				m.line = n.Line
				m.routeRule(m.fill(n.Value))
			}
		} else if section == "hosts" && value.Kind == yaml.MappingNode {
			for j := 0; j < len(value.Content); j += 2 {
				key, target := value.Content[j], value.Content[j+1]
				m.line = key.Line
				if target.Kind != yaml.ScalarNode {
					m.warn("unsupported Stash hosts entry")
					continue
				}
				m.routeHost(m.fill(key.Value), m.fill(target.Value))
			}
		} else {
			m.warn("unsupported Stash routing section")
		}
	}
	var providers map[string]struct{ URL, Payload string }
	if v := root["script-providers"].value; v != nil {
		if err := v.Decode(&providers); err != nil {
			m.err = fmt.Errorf("invalid Stash script providers")
			return
		}
	}
	for _, section := range []string{"http", "cron"} {
		group := root[section].value
		if group == nil {
			continue
		}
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
				case "url-rewrite", "rewrite", "body-rewrite", "header-rewrite":
					m.rewriteLine(m.fill(node.Value), key.Value == "body-rewrite")
				case "script":
					var opts map[string]string
					if node.Decode(&opts) != nil || opts == nil {
						m.warn("invalid Stash script")
						continue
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
				case "mock":
					var mock struct {
						Match, Text, Body, Base64 string
						Code                      string `yaml:"status-code"`
						Headers                   map[string]string
					}
					if node.Decode(&mock) != nil || (mock.Base64 != "" && (mock.Text != "" || mock.Body != "")) {
						m.warn("unsupported Stash mock")
						continue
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
							continue
						}
						body = data
					}
					m.localAnswer(m.fill(mock.Match), body, m.fill(mock.Code), mock.Headers)
				default:
					m.warn("unsupported Stash setting")
				}
			}
		}
	}
}
