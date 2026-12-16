package libmihomo

import (
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"maps"
	"net/url"
	"reflect"
	"slices"
	"strconv"
	"strings"

	"github.com/metacubex/mihomo/common/convert"
	"go.yaml.in/yaml/v3"
)

type proxyEditorProfile struct {
	document                  yaml.Node
	proxies, groups           *yaml.Node
	nodesByName, groupsByName map[string]*yaml.Node
	nodes                     []map[string]string
	groupNames                []string
}

func readProxyProfile(source string) (*proxyEditorProfile, error) {
	p := &proxyEditorProfile{
		nodesByName: make(map[string]*yaml.Node), groupsByName: make(map[string]*yaml.Node),
		nodes: []map[string]string{}, groupNames: []string{},
	}
	reader := yaml.NewDecoder(strings.NewReader(source))
	if err := reader.Decode(&p.document); err != nil {
		return nil, err
	}
	if err := reader.Decode(new(yaml.Node)); err != io.EOF {
		return nil, errors.New("expected a single YAML document")
	}
	root := p.document.Content[0]
	if root.Kind != yaml.MappingNode {
		return nil, editorError("profile", root, "expected a YAML mapping")
	}
	fields, err := editorPairs(root, "profile")
	if err != nil {
		return nil, err
	}
	p.proxies, p.groups = fields["proxies"].value, fields["proxy-groups"].value
	for _, key := range []string{"proxies", "proxy-groups"} {
		seq := fields[key].value
		if seq == nil || seq.ShortTag() == "!!null" {
			continue
		}
		if seq.Kind != yaml.SequenceNode {
			return nil, editorError(key, seq, "use the YAML editor for shared or complex lists")
		}
		for _, item := range seq.Content {
			var values map[string]any
			if err := item.Decode(&values); err != nil {
				return nil, err
			}
			name := proxyName(values)
			if name == "" || p.nodesByName[name] != nil || p.groupsByName[name] != nil {
				return nil, editorError(key, item, "expected a unique name")
			}
			if key == "proxies" {
				fields, err := projectProxyFields(values)
				if err != nil {
					return nil, err
				}
				p.nodes = append(p.nodes, fields)
				p.nodesByName[name] = item
			} else {
				p.groupNames = append(p.groupNames, name)
				p.groupsByName[name] = item
			}
		}
	}
	return p, nil
}

// The core's weakly typed decoder accepts unquoted numeric and boolean names.
func proxyName(fields map[string]any) string {
	switch v := fields["name"].(type) {
	case string, bool, int, uint64, float64:
		return fmt.Sprint(v)
	default:
		return ""
	}
}

// Scalar controls use their plain text. Composite, union and extension
// fields use JSON so the bridge retains types inside arbitrary nested values.
func projectProxyFields(values map[string]any) (map[string]string, error) {
	protocol, _ := values["type"].(string)
	fields := make(map[string]string, len(values))
	for key, value := range values {
		switch proxyFieldKind(protocol, key) {
		case "string", "bool", "integer", "number":
			if value != nil {
				fields[key] = fmt.Sprint(value)
			}
		default:
			encoded, err := json.Marshal(value)
			if err != nil {
				return nil, fmt.Errorf("cannot represent proxy option %q in the editor: %w", key, err)
			}
			fields[key] = string(encoded)
		}
	}
	return fields, nil
}

func proxyFieldKind(protocol, key string) string {
	if key == "type" || key == "name" {
		return "string"
	}
	return proxySchemaKind(protocol, key)
}

func ReadProxyNodes(source string) ([]byte, error) {
	p, err := readProxyProfile(source)
	if err != nil {
		return nil, err
	}
	return json.Marshal(struct {
		Nodes  []map[string]string `json:"nodes"`
		Groups []string            `json:"groups"`
	}{p.nodes, p.groupNames})
}

var errInvalidProxyLink = errors.New("invalid or unsupported node link")

func ImportProxyLink(link string) ([]byte, error) {
	link = strings.TrimSpace(link)
	scheme, body, ok := strings.Cut(link, "://")
	if !ok || strings.ContainsAny(link, "\r\n") {
		return nil, errInvalidProxyLink
	}
	scheme = strings.ToLower(scheme)
	if scheme == `vless\` {
		scheme = "vless"
		link = "vless://" + body
	}
	var encodedVLESS *url.URL
	if scheme == "vless" {
		var err error
		encodedVLESS, err = normalizeEncodedVLESS(body)
		if err != nil {
			return nil, err
		}
		if encodedVLESS != nil {
			link = encodedVLESS.String()
		}
	}
	// The upstream V-share converter logs the complete URI on malformed
	// endpoints and WebSocket early-data values. Reject those before calling it.
	if scheme == "vless" || (scheme == "vmess" && strings.Contains(body, "@")) {
		u, err := url.Parse(link)
		if err != nil || u.Hostname() == "" || u.Port() == "" {
			return nil, errInvalidProxyLink
		}
		if ed := u.Query().Get("ed"); ed != "" {
			if _, err := strconv.Atoi(ed); err != nil {
				return nil, errInvalidProxyLink
			}
		}
	} else if scheme == "vmess" {
		decoded, err := convert.TryDecodeBase64(body)
		if err != nil || !json.Valid(decoded) {
			return nil, errInvalidProxyLink
		}
		link = "vmess://" + base64.RawStdEncoding.EncodeToString(decoded)
	}
	rows, err := convert.ConvertsV2Ray([]byte(link))
	if err != nil || len(rows) != 1 {
		return nil, errInvalidProxyLink
	}
	node := rows[0]
	if encodedVLESS != nil {
		if udp, err := strconv.ParseBool(encodedVLESS.Query().Get("udp")); err == nil {
			node["udp"] = udp
		}
	}
	switch scheme {
	case "http", "https", "socks", "socks5", "socks5h":
		// The subscription converter also accepts base64 userinfo. Standard URL
		// credentials need percent decoding and may themselves contain colons.
		u, err := url.Parse(link)
		if err != nil {
			return nil, errInvalidProxyLink
		}
		if password, present := u.User.Password(); present {
			node["username"], node["password"] = u.User.Username(), password
		}
		delete(node, "skip-cert-verify")
	}
	fields, err := projectProxyFields(node)
	if err != nil {
		return nil, err
	}
	if fields["server"] == "" {
		return nil, errInvalidProxyLink
	}
	if fields["name"] == "" {
		node["name"] = fields["server"]
		fields["name"] = fields["server"]
	}
	template, err := yaml.Marshal(node)
	if err != nil {
		return nil, err
	}
	return json.Marshal(struct {
		Fields   map[string]string `json:"fields"`
		Template string            `json:"template"`
	}{fields, string(template)})
}

// Shadowrocket encodes the authority as base64([cipher:]UUID@host:port).
func normalizeEncodedVLESS(body string) (*url.URL, error) {
	end := strings.IndexAny(body, "?#")
	if end < 0 {
		end = len(body)
	}
	authority := body[:end]
	if strings.Contains(authority, "@") {
		return nil, nil
	}
	decoded, err := convert.TryDecodeBase64(authority)
	if err != nil {
		return nil, errInvalidProxyLink
	}
	userinfo, endpoint, ok := strings.Cut(string(decoded), "@")
	if !ok || strings.ContainsAny(string(decoded), "/?#\r\n") || strings.Contains(endpoint, "@") {
		return nil, errInvalidProxyLink
	}
	uuid := userinfo
	if cipher, id, found := strings.Cut(userinfo, ":"); found {
		switch strings.ToLower(cipher) {
		case "", "auto", "none":
			uuid = id
		default:
			return nil, errInvalidProxyLink
		}
	}
	if uuid == "" || strings.Contains(uuid, ":") {
		return nil, errInvalidProxyLink
	}
	u, err := url.Parse("vless://" + uuid + "@" + endpoint + body[end:])
	if err != nil || u.Hostname() == "" {
		return nil, errInvalidProxyLink
	}
	if port, err := strconv.ParseUint(u.Port(), 10, 16); err != nil || port == 0 {
		return nil, errInvalidProxyLink
	}
	query := u.Query()
	if u.Fragment == "" {
		u.Fragment = query.Get("remarks")
		if u.Fragment == "" {
			u.Fragment = query.Get("remark")
		}
	}
	if query.Get("sni") == "" && query.Get("peer") != "" {
		query.Set("sni", query.Get("peer"))
	}
	if query.Get("security") == "" {
		if tls, _ := strconv.ParseBool(query.Get("tls")); query.Get("pbk") != "" {
			query.Set("security", "reality")
		} else if tls {
			query.Set("security", "tls")
		}
	}
	if query.Get("flow") == "" && query.Get("xtls") == "2" {
		query.Set("flow", "xtls-rprx-vision")
	}
	u.RawQuery = query.Encode()
	return u, nil
}

func proxyString(s string) *yaml.Node {
	return &yaml.Node{Kind: yaml.ScalarNode, Tag: "!!str", Value: s}
}

func proxyList(parent *yaml.Node, key string, list *yaml.Node) (*yaml.Node, error) {
	if list == nil {
		list = &yaml.Node{Kind: yaml.SequenceNode, Tag: "!!seq"}
		parent.Content = append(parent.Content, proxyString(key), list)
	} else if list.Anchor != "" {
		return nil, editorError(key, list, "use the YAML editor for an anchored list")
	} else if list.ShortTag() == "!!null" {
		list.Kind, list.Tag, list.Value, list.Style = yaml.SequenceNode, "!!seq", "", 0
	} else if list.Kind != yaml.SequenceNode {
		return nil, editorError(key, list, "expected an editable list")
	}
	return list, nil
}

func proxyOptionValue(protocol, key, text string) (*yaml.Node, error) {
	kind := proxyFieldKind(protocol, key)
	if kind == "string" {
		return proxyString(text), nil
	}
	var scalar yaml.Node
	switch kind {
	case "integer":
		if key == "port" {
			port, err := strconv.ParseUint(text, 10, 16)
			if err != nil || port == 0 {
				return nil, errors.New("port must be between 1 and 65535")
			}
		}
		if n, err := strconv.ParseInt(text, 10, 64); err == nil {
			return &scalar, scalar.Encode(n)
		}
		n, err := strconv.ParseUint(text, 10, 64)
		if err != nil {
			return nil, fmt.Errorf("%s: expected an integer", key)
		}
		return &scalar, scalar.Encode(n)
	case "bool":
		if text != "true" && text != "false" {
			return nil, fmt.Errorf("%s: expected true or false", key)
		}
		return &scalar, scalar.Encode(text == "true")
	}
	// Parse JSON before YAML to reject YAML-only constructs, and canonicalize
	// escaped Unicode (including surrogate pairs). UseNumber preserves uint64s.
	var value any
	decoder := json.NewDecoder(strings.NewReader(text))
	decoder.UseNumber()
	if !json.Valid([]byte(text)) || decoder.Decode(&value) != nil {
		return nil, fmt.Errorf("%s: expected a JSON value", key)
	}
	switch kind {
	case "number":
		if _, ok := value.(json.Number); !ok {
			return nil, fmt.Errorf("%s: expected a number", key)
		}
	case "object":
		if _, ok := value.(map[string]any); !ok {
			return nil, fmt.Errorf("%s: expected an object", key)
		}
	case "array":
		if _, ok := value.([]any); !ok {
			return nil, fmt.Errorf("%s: expected an array", key)
		}
	}
	encoded, err := json.Marshal(value)
	if err != nil {
		return nil, err
	}
	var doc yaml.Node
	if err := yaml.Unmarshal(encoded, &doc); err != nil {
		return nil, err
	}
	return doc.Content[0], nil
}

// Keep original comments, scalar spelling and map order on unchanged children
// of a compound option. Change only the keys/items present in the new value.
func mergeProxyOption(before, after *yaml.Node) (*yaml.Node, error) {
	if before == nil {
		return after, nil
	}
	if sameEditorNode(before, after) {
		return before, nil
	}
	if before.Anchor != "" || before.Kind == yaml.AliasNode {
		// The form sees the resolved value of an alias. Preserve a shared
		// subtree when a sibling was edited and its value still matches.
		if after != nil {
			var previous, next any
			if before.Decode(&previous) == nil && after.Decode(&next) == nil && reflect.DeepEqual(previous, next) {
				return before, nil
			}
		}
		return nil, editorError("proxy", before, "use the YAML editor to change a shared value")
	}
	if after == nil || before.Kind != after.Kind {
		for _, child := range before.Content {
			if _, err := mergeProxyOption(child, nil); err != nil {
				return nil, err
			}
		}
	} else {
		switch before.Kind {
		case yaml.MappingNode:
			original, err := editorPairs(before, "proxy")
			if err != nil {
				return nil, err
			}
			updated, err := editorPairs(after, "proxy")
			if err != nil {
				return nil, err
			}
			content := make([]*yaml.Node, 0, len(after.Content))
			for i := 0; i < len(before.Content); i += 2 {
				k := before.Content[i]
				merged, err := mergeProxyOption(before.Content[i+1], updated[k.Value].value)
				if err != nil {
					return nil, err
				}
				if merged != nil {
					content = append(content, k, merged)
				}
			}
			for i := 0; i < len(after.Content); i += 2 {
				k := after.Content[i]
				if original[k.Value].value == nil {
					content = append(content, k, after.Content[i+1])
				}
			}
			before.Content = content
			return before, nil
		case yaml.SequenceNode:
			for i, child := range before.Content {
				var replacement *yaml.Node
				if i < len(after.Content) {
					replacement = after.Content[i]
				}
				merged, err := mergeProxyOption(child, replacement)
				if err != nil {
					return nil, err
				}
				if replacement != nil {
					after.Content[i] = merged
				}
			}
			before.Content = after.Content
			return before, nil
		case yaml.ScalarNode:
			if before.ShortTag() == after.ShortTag() {
				after.Style = before.Style
			}
		}
	}
	if after != nil {
		after.HeadComment, after.LineComment, after.FootComment = before.HeadComment, before.LineComment, before.FootComment
	}
	return after, nil
}

func patchProxyFields(node *yaml.Node, changes map[string]*string) error {
	if node.Kind != yaml.MappingNode || node.Anchor != "" {
		return editorError("proxy", node, "use the YAML editor for a shared node")
	}
	fields, err := editorPairs(node, "proxy")
	if err != nil {
		return err
	}
	var protocol string
	if t := fields["type"].value; t != nil {
		protocol = t.Value
	}
	if t := changes["type"]; t != nil {
		if protocol != "" && *t != protocol {
			return errors.New("cannot change the protocol of an existing node")
		}
		protocol = *t
	}
	for _, key := range slices.Sorted(maps.Keys(changes)) {
		if strings.TrimSpace(key) == "" {
			return errors.New("enter a proxy option name")
		}
		before := fields[key].value
		var after *yaml.Node
		if value := changes[key]; value != nil {
			after, err = proxyOptionValue(protocol, key, *value)
			if err != nil {
				return err
			}
		}
		merged, err := mergeProxyOption(before, after)
		if err != nil {
			return err
		}
		switch {
		case before == nil:
			if merged != nil {
				node.Content = append(node.Content, proxyString(key), merged)
			}
		case merged == nil:
			idx := slices.Index(node.Content, fields[key].key)
			node.Content = slices.Delete(node.Content, idx, idx+2)
		default:
			*before = *merged
		}
	}
	return nil
}

// PatchProxyNode applies a single draft to the profile snapshot used to open
// the form. ProfileStore validates the result and compares that snapshot at save.
func PatchProxyNode(source, originalName, template, group string, changesJSON []byte) (string, error) {
	p, err := readProxyProfile(source)
	if err != nil {
		return "", err
	}
	var changes map[string]*string
	if err := json.Unmarshal(changesJSON, &changes); err != nil {
		return "", err
	}
	node := p.nodesByName[originalName]
	if originalName != "" {
		if node == nil {
			return "", errors.New("node no longer exists")
		}
		if p.proxies.Anchor != "" {
			return "", errors.New("use the YAML editor for an anchored proxy list")
		}
		if name, ok := changes["name"]; ok && (name == nil || *name != originalName) {
			return "", errors.New("use the YAML editor to rename a referenced node")
		}
	} else {
		node = &yaml.Node{Kind: yaml.MappingNode, Tag: "!!map"}
		if template != "" {
			var imported yaml.Node
			if err := yaml.Unmarshal([]byte(template), &imported); err != nil {
				return "", err
			}
			if len(imported.Content) != 1 {
				return "", errors.New("invalid imported node")
			}
			node = imported.Content[0]
		}
		seq, err := proxyList(p.document.Content[0], "proxies", p.proxies)
		if err != nil {
			return "", err
		}
		seq.Content = append(seq.Content, node)
	}
	if err := patchProxyFields(node, changes); err != nil {
		return "", err
	}
	var fields map[string]any
	if err := node.Decode(&fields); err != nil {
		return "", err
	}
	name := proxyName(fields)
	kind, _ := fields["type"].(string)
	if strings.TrimSpace(name) == "" || kind == "" {
		return "", errors.New("enter a name and protocol")
	}
	if originalName == "" {
		if p.nodesByName[name] != nil || p.groupsByName[name] != nil {
			return "", fmt.Errorf("name %q is already in use", name)
		}

	}
	if group != "" {
		g := p.groupsByName[group]
		if g == nil {
			return "", errors.New("proxy group no longer exists")
		}
		if g.Kind != yaml.MappingNode || g.Anchor != "" || p.groups.Anchor != "" {
			return "", editorError(group, g, "use the YAML editor for a shared group")
		}
		pairs, err := editorPairs(g, group)
		if err != nil {
			return "", err
		}
		members, err := proxyList(g, "proxies", pairs["proxies"].value)
		if err != nil {
			return "", err
		}
		if !slices.ContainsFunc(members.Content, func(n *yaml.Node) bool { return n.Kind == yaml.ScalarNode && n.Value == name }) {
			members.Content = append(members.Content, proxyString(name))
		}
	}
	var output strings.Builder
	enc := yaml.NewEncoder(&output)
	enc.SetIndent(2)
	if err := enc.Encode(&p.document); err != nil {
		return "", err
	}
	if err := enc.Close(); err != nil {
		return "", err
	}
	result := output.String()
	var check yaml.Node
	if err := yaml.Unmarshal([]byte(result), &check); err != nil || !sameEditorNode(&p.document, &check) {
		return "", errors.New("could not preserve the profile structure; use the YAML editor")
	}
	return result, nil
}
