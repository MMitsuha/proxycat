package libmihomo

import (
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"strings"

	"go.yaml.in/yaml/v3"
)

// MergeProfiles merges two or more mihomo profile YAML documents into one.
// sourcesJSON is a JSON array of YAML strings. The first profile supplies
// the base document — every top-level setting the merge does not combine is
// taken from it — and the remaining profiles contribute, in order:
//
//   - proxies and proxy-groups: entries are appended and deduplicated by
//     name. A group that repeats an earlier group's name keeps the first
//     definition and gains the member names it does not list yet.
//   - proxy-providers, rule-providers and sub-rules: mapping entries are appended; the first occurrence
//     of a name wins.
//   - rules: exact duplicates are dropped. MATCH fallbacks follow the specific
//     rules, keeping source order within each set.
//   - mitm: enabled interception scopes are unioned when a single block
//     can represent the result. Rules are appended with exact duplicates
//     dropped. Jobs keep the first definition of each name. The merge
//     refuses to broaden a rule's scope or activate disabled blocks.
//
// Content moved out of a later profile must not use YAML anchors or
// aliases; the merge fails instead of producing a document whose
// references could silently rebind. The result keeps the base profile's
// comments and scalar styles, is encoded with two-space indentation, and
// still requires mihomo validation before it is saved — the caller's
// import path performs that check.
func MergeProfiles(sourcesJSON []byte) ([]byte, error) {
	var sources []string
	if err := json.Unmarshal(sourcesJSON, &sources); err != nil {
		return nil, fmt.Errorf("could not decode the merge input: %w", err)
	}
	if len(sources) < 2 {
		return nil, errors.New("merging requires at least two profiles")
	}
	roots := make([]*yaml.Node, len(sources))
	for i, source := range sources {
		root, err := parseMergeSource(i, source)
		if err != nil {
			return nil, err
		}
		roots[i] = root
	}
	m := &profileMerger{
		seenProxies:   map[string]bool{},
		seenGroups:    map[string]*yaml.Node{},
		seenRules:     map[string]bool{},
		seenMitmRules: map[string]bool{},
	}
	if err := m.seed(roots[0], 0); err != nil {
		return nil, err
	}
	mitmScope, err := mergedMitmScope(roots)
	if err != nil {
		return nil, err
	}
	for i, root := range roots[1:] {
		if err := m.mergeSource(root, i+1, mitmScope.Enable); err != nil {
			return nil, err
		}
	}
	if mitmScope.Enable {
		if err := m.applyMitmScope(mitmScope); err != nil {
			return nil, err
		}
	}
	// A fallback may decline a connection (for example MATCH,PASS), so
	// preserve distinct fallbacks and their relative priority.
	if rules := sectionValue(m.base, "rules"); rules != nil {
		var specific, fallbacks []*yaml.Node
		for _, item := range rules.Content {
			rule := item
			if rule.Kind == yaml.AliasNode {
				rule = rule.Alias
			}
			kind, _, _ := strings.Cut(rule.Value, ",")
			if strings.EqualFold(strings.TrimSpace(kind), "MATCH") {
				fallbacks = append(fallbacks, item)
			} else {
				specific = append(specific, item)
			}
		}
		rules.Content = append(specific, fallbacks...)
	}
	return m.encode()
}

type profileMerger struct {
	base          *yaml.Node // first profile's root mapping
	seenProxies   map[string]bool
	seenGroups    map[string]*yaml.Node
	seenRules     map[string]bool
	seenMitmRules map[string]bool
}

func parseMergeSource(index int, source string) (*yaml.Node, error) {
	reader := yaml.NewDecoder(strings.NewReader(source))
	var doc yaml.Node
	if err := reader.Decode(&doc); err != nil {
		if errors.Is(err, io.EOF) {
			return nil, fmt.Errorf("profile %d is empty", index+1)
		}
		return nil, fmt.Errorf("profile %d: %w", index+1, err)
	}
	var extra yaml.Node
	if err := reader.Decode(&extra); err == nil {
		return nil, fmt.Errorf("profile %d: expected a single YAML document", index+1)
	} else if !errors.Is(err, io.EOF) {
		return nil, fmt.Errorf("profile %d: %w", index+1, err)
	}
	root := &doc
	if doc.Kind == yaml.DocumentNode {
		if len(doc.Content) != 1 {
			return nil, fmt.Errorf("profile %d: expected a single YAML document", index+1)
		}
		root = doc.Content[0]
	}
	if root.Kind == yaml.ScalarNode && root.ShortTag() == "!!null" {
		return nil, fmt.Errorf("profile %d is empty", index+1)
	}
	if root.Kind != yaml.MappingNode {
		return nil, fmt.Errorf("profile %d: expected a YAML mapping", index+1)
	}
	return root, nil
}

type mergeField struct{ key, value *yaml.Node }

func mergeFields(mapping *yaml.Node, index int, kind string) ([]mergeField, error) {
	var fields []mergeField
	seen := map[string]bool{}
	for i := 0; i+1 < len(mapping.Content); i += 2 {
		key := mapping.Content[i]
		if key.Kind != yaml.ScalarNode {
			return nil, fmt.Errorf("profile %d: the %s contains a complex key", index+1, kind)
		}
		if key.ShortTag() == "!!merge" {
			return nil, inheritedMergeFieldError(index, kind)
		}
		if seen[key.Value] {
			return nil, fmt.Errorf("profile %d: duplicate %s %q", index+1, kind, key.Value)
		}
		seen[key.Value] = true
		fields = append(fields, mergeField{key, mapping.Content[i+1]})
	}
	return fields, nil
}

func inheritedMergeFieldError(index int, section string) error {
	return fmt.Errorf("profile %d: %s uses YAML merge keys (<<). Expand the inherited fields before merging profiles", index+1, section)
}

func hasMergeKey(mapping *yaml.Node) bool {
	if mapping == nil || mapping.Kind != yaml.MappingNode {
		return false
	}
	for i := 0; i+1 < len(mapping.Content); i += 2 {
		if mapping.Content[i].ShortTag() == "!!merge" {
			return true
		}
	}
	return false
}

func findField(fields []mergeField, name string) *yaml.Node {
	for _, f := range fields {
		if f.key.Value == name {
			return f.value
		}
	}
	return nil
}

// sourceSequence resolves a list-valued section of a source document. An
// explicit null counts as absent; a non-list value is an error.
func sourceSequence(fields []mergeField, key string, index int) (*yaml.Node, bool, error) {
	v := findField(fields, key)
	if v == nil {
		return nil, false, nil
	}
	if v.Kind == yaml.ScalarNode && v.ShortTag() == "!!null" {
		return nil, false, nil
	}
	if v.Kind != yaml.SequenceNode {
		return nil, false, fmt.Errorf("profile %d: %s must be a list", index+1, key)
	}
	return v, true, nil
}

func sourceMapping(fields []mergeField, key string, index int) (*yaml.Node, error) {
	v := findField(fields, key)
	if v == nil {
		return nil, nil
	}
	if v.Kind == yaml.ScalarNode && v.ShortTag() == "!!null" {
		return nil, nil
	}
	if v.Kind != yaml.MappingNode {
		return nil, fmt.Errorf("profile %d: %s must be a mapping", index+1, key)
	}
	return v, nil
}

func mappingValue(mapping *yaml.Node, key string) (*yaml.Node, bool) {
	if mapping == nil || mapping.Kind != yaml.MappingNode {
		return nil, false
	}
	for i := 0; i+1 < len(mapping.Content); i += 2 {
		if mapping.Content[i].Value == key {
			return mapping.Content[i+1], true
		}
	}
	return nil, false
}

// sectionValue resolves a top-level section of the base document, treating
// an explicit null as absent.
func sectionValue(root *yaml.Node, key string) *yaml.Node {
	v, ok := mappingValue(root, key)
	if !ok {
		return nil
	}
	if v.Kind == yaml.ScalarNode && v.ShortTag() == "!!null" {
		return nil
	}
	return v
}

// checkMergeable rejects anchors and aliases in content that is about to
// move into the merged document. An alias would otherwise rebind to an
// anchor of another profile, or dangle once its own document is gone.
func checkMergeable(n *yaml.Node, section string, index int) error {
	if n.Kind == yaml.AliasNode || n.Anchor != "" {
		return fmt.Errorf("profile %d: %s uses YAML anchors or aliases, which cannot be merged automatically", index+1, section)
	}
	for _, child := range n.Content {
		if err := checkMergeable(child, section, index); err != nil {
			return err
		}
	}
	return nil
}

func mergeItemName(item *yaml.Node, section string, index int) (string, error) {
	if item.Kind != yaml.MappingNode {
		return "", fmt.Errorf("profile %d: every %s entry must be a mapping with a name", index+1, section)
	}
	for i := 0; i+1 < len(item.Content); i += 2 {
		if item.Content[i].Value != "name" {
			continue
		}
		v := item.Content[i+1]
		if v.Kind != yaml.ScalarNode || v.ShortTag() == "!!null" || v.Value == "" {
			return "", fmt.Errorf("profile %d: every %s entry needs a non-empty name", index+1, section)
		}
		return v.Value, nil
	}
	return "", fmt.Errorf("profile %d: every %s entry needs a name", index+1, section)
}

func yamlNodeKey(n *yaml.Node) (string, error) {
	out, err := yaml.Marshal(n)
	if err != nil {
		return "", err
	}
	return string(out), nil
}

// seed registers the first profile's own entries so later profiles are
// deduplicated against them.
func (m *profileMerger) seed(root *yaml.Node, index int) error {
	m.base = root
	fields, err := mergeFields(root, index, "top-level document")
	if err != nil {
		return err
	}
	for _, key := range []string{"proxies", "proxy-groups"} {
		seq, present, err := sourceSequence(fields, key, index)
		if err != nil {
			return err
		}
		if !present {
			continue
		}
		for _, item := range seq.Content {
			name, err := mergeItemName(item, key, index)
			if err != nil {
				return err
			}
			if key == "proxies" {
				m.seenProxies[name] = true
			} else {
				m.seenGroups[name] = item
			}
		}
	}
	rules, present, err := sourceSequence(fields, "rules", index)
	if err != nil {
		return err
	}
	if present {
		for _, item := range rules.Content {
			key, err := yamlNodeKey(item)
			if err != nil {
				return err
			}
			m.seenRules[key] = true
		}
	}
	if mitm := sectionValue(root, "mitm"); mitm != nil {
		if list, ok := mappingValue(mitm, "rules"); ok && list.Kind == yaml.SequenceNode {
			for _, item := range list.Content {
				key, err := yamlNodeKey(item)
				if err != nil {
					return err
				}
				m.seenMitmRules[key] = true
			}
		}
	}
	return nil
}

func (m *profileMerger) mergeSource(root *yaml.Node, index int, enabledMitm bool) error {
	fields, err := mergeFields(root, index, "top-level document")
	if err != nil {
		return err
	}
	if err := m.mergeProxies(fields, index); err != nil {
		return err
	}
	if err := m.mergeGroups(fields, index); err != nil {
		return err
	}
	for _, section := range []string{"proxy-providers", "rule-providers", "sub-rules"} {
		if err := m.mergeNamedMapping(fields, index, section); err != nil {
			return err
		}
	}
	if err := m.mergeRules(fields, index); err != nil {
		return err
	}
	return m.mergeMitm(fields, index, enabledMitm)
}

func (m *profileMerger) mergeProxies(fields []mergeField, index int) error {
	seq, present, err := sourceSequence(fields, "proxies", index)
	if err != nil || !present {
		return err
	}
	if err := checkMergeable(seq, "proxies", index); err != nil {
		return err
	}
	var additions []*yaml.Node
	for _, item := range seq.Content {
		name, err := mergeItemName(item, "proxies", index)
		if err != nil {
			return err
		}
		if m.seenProxies[name] {
			continue
		}
		if _, groupTaken := m.seenGroups[name]; groupTaken {
			continue
		}
		m.seenProxies[name] = true
		additions = append(additions, item)
	}
	if len(additions) == 0 {
		return nil
	}
	baseSeq, err := m.baseSequence("proxies")
	if err != nil {
		return err
	}
	baseSeq.Content = append(baseSeq.Content, additions...)
	return nil
}

func (m *profileMerger) mergeGroups(fields []mergeField, index int) error {
	seq, present, err := sourceSequence(fields, "proxy-groups", index)
	if err != nil || !present {
		return err
	}
	var additions []*yaml.Node
	for _, item := range seq.Content {
		name, err := mergeItemName(item, "proxy-groups", index)
		if err != nil {
			return err
		}
		if m.seenProxies[name] {
			continue
		}
		if existing, duplicate := m.seenGroups[name]; duplicate {
			if _, err := mergeFields(item, index, "proxy group"); err != nil {
				return err
			}
			// Nothing moves, so the incoming group may keep its anchors;
			// only plain member strings are ever copied over.
			for _, key := range []string{"proxies", "use"} {
				if err := mergeGroupMembers(existing, item, key, index); err != nil {
					return err
				}
			}
			continue
		}
		if err := checkMergeable(item, "proxy-groups", index); err != nil {
			return err
		}
		m.seenGroups[name] = item
		additions = append(additions, item)
	}
	if len(additions) == 0 {
		return nil
	}
	baseSeq, err := m.baseSequence("proxy-groups")
	if err != nil {
		return err
	}
	baseSeq.Content = append(baseSeq.Content, additions...)
	return nil
}

// Copy only plain member names so aliases from a later document never rebind.
func mergeGroupMembers(existing, incoming *yaml.Node, key string, index int) error {
	src, ok := mappingValue(incoming, key)
	if !ok || src.ShortTag() == "!!null" {
		return nil
	}
	if src.Kind != yaml.SequenceNode {
		return fmt.Errorf("profile %d: proxy-group %s must be a list", index+1, key)
	}
	if len(src.Content) == 0 {
		return nil
	}
	if hasMergeKey(existing) {
		return errors.New("the first definition of a proxy group uses YAML merge keys (<<). Expand the inherited fields before merging profiles")
	}
	if existing.Anchor != "" {
		return fmt.Errorf("cannot extend an anchored proxy group")
	}
	dst, err := listInSection(existing, key, "proxy-group."+key)
	if err != nil {
		return err
	}
	members := map[string]bool{}
	for _, n := range dst.Content {
		members[n.Value] = true
	}
	for _, n := range src.Content {
		if n.Kind != yaml.ScalarNode || n.ShortTag() == "!!null" {
			return fmt.Errorf("profile %d: proxy-group %s entries must be plain names", index+1, key)
		}
		if !members[n.Value] {
			members[n.Value] = true
			dst.Content = append(dst.Content, proxyString(n.Value))
		}
	}
	return nil
}

func (m *profileMerger) mergeNamedMapping(fields []mergeField, index int, section string) error {
	src, err := sourceMapping(fields, section, index)
	if err != nil || src == nil {
		return err
	}
	if hasMergeKey(src) {
		return inheritedMergeFieldError(index, section)
	}
	if hasMergeKey(sectionValue(m.base, section)) {
		return inheritedMergeFieldError(0, section)
	}
	if err := checkMergeable(src, section, index); err != nil {
		return err
	}

	added := map[string]bool{}
	var pairs []*yaml.Node
	for i := 0; i+1 < len(src.Content); i += 2 {
		key, value := src.Content[i], src.Content[i+1]
		if key.Kind != yaml.ScalarNode {
			return fmt.Errorf("profile %d: %s names must be plain strings", index+1, section)
		}
		if _, exists := mappingValue(sectionValue(m.base, section), key.Value); exists {
			continue
		}
		if added[key.Value] {
			continue
		}
		added[key.Value] = true
		pairs = append(pairs, key, value)
	}
	if len(pairs) == 0 {
		return nil
	}
	baseMapping, err := m.baseMapping(section)
	if err != nil {
		return err
	}
	baseMapping.Content = append(baseMapping.Content, pairs...)
	return nil
}

func (m *profileMerger) mergeRules(fields []mergeField, index int) error {
	seq, present, err := sourceSequence(fields, "rules", index)
	if err != nil || !present {
		return err
	}
	if err := checkMergeable(seq, "rules", index); err != nil {
		return err
	}
	var additions []*yaml.Node
	for _, item := range seq.Content {
		key, err := yamlNodeKey(item)
		if err != nil {
			return err
		}
		if m.seenRules[key] {
			continue
		}
		m.seenRules[key] = true
		additions = append(additions, item)
	}
	if len(additions) == 0 {
		return nil
	}
	baseSeq, err := m.baseSequence("rules")
	if err != nil {
		return err
	}
	baseSeq.Content = append(baseSeq.Content, additions...)
	return nil
}

func (m *profileMerger) mergeMitm(fields []mergeField, index int, enabledMitm bool) error {
	src, err := sourceMapping(fields, "mitm", index)
	if err != nil || src == nil {
		return err
	}
	if err := checkMergeable(src, "mitm", index); err != nil {
		return err
	}
	srcFields, err := mergeFields(src, index, "mitm block")
	if err != nil {
		return err
	}
	enable := false
	if value := findField(srcFields, "enable"); value != nil {
		if err := value.Decode(&enable); err != nil {
			return fmt.Errorf("profile %d: invalid mitm.enable: %w", index+1, err)
		}
	}
	if sectionValue(m.base, "mitm") == nil && !enable {
		// Without interception, a block carrying only "enable: false"
		// would add noise; real content still deserves a home.
		contributes := false
		for _, f := range srcFields {
			if f.key.Value != "enable" {
				contributes = true
				break
			}
		}
		if !contributes {
			return nil
		}
	}
	baseMitm, err := m.baseMapping("mitm")
	if err != nil {
		return err
	}
	for _, f := range srcFields {
		switch f.key.Value {
		case "enable":
			// The combined scope supplies the enabled state.
		case "domain", "exclude-domain", "ports":
			if !enabledMitm {
				if err := mergeScalarList(baseMitm, f.key.Value, "mitm."+f.key.Value, f.value, index); err != nil {
					return err
				}
			}
		case "rules":
			if err := m.mergeMitmRules(baseMitm, f.value, index); err != nil {
				return err
			}
		case "jobs":
			if err := mergeMitmJobs(baseMitm, f.value, index); err != nil {
				return err
			}
		default:
			if enabledMitm && (f.key.Value == "encrypted-sni-policy" || f.key.Value == "auto-quic-fallback") {
				continue
			}
			if _, exists := mappingValue(baseMitm, f.key.Value); exists {
				continue
			}
			baseMitm.Content = append(baseMitm.Content, f.key, f.value)
		}
	}
	return nil
}

func mergeMitmJobs(block, src *yaml.Node, index int) error {
	if src.ShortTag() == "!!null" {
		return nil
	}
	if src.Kind != yaml.SequenceNode {
		return fmt.Errorf("profile %d: mitm.jobs must be a list", index+1)
	}
	dst, err := listInSection(block, "jobs", "mitm.jobs")
	if err != nil {
		return err
	}
	seen := make(map[string]bool)
	for _, list := range []*yaml.Node{dst, src} {
		for _, item := range list.Content {
			var job struct{ Name string }
			if err := item.Decode(&job); err != nil {
				return fmt.Errorf("invalid mitm.jobs entry: %w", err)
			}
			name := strings.TrimSpace(job.Name)
			if list == src && (name == "" || !seen[name]) {
				dst.Content = append(dst.Content, item)
			}
			seen[name] = true
		}
	}
	return nil
}

func (m *profileMerger) mergeMitmRules(baseMitm, src *yaml.Node, index int) error {
	if src.Kind != yaml.SequenceNode {
		return fmt.Errorf("profile %d: mitm.rules must be a list", index+1)
	}
	var additions []*yaml.Node
	for _, item := range src.Content {
		key, err := yamlNodeKey(item)
		if err != nil {
			return err
		}
		if m.seenMitmRules[key] {
			continue
		}
		m.seenMitmRules[key] = true
		additions = append(additions, item)
	}
	if len(additions) == 0 {
		return nil
	}
	baseList, err := listInSection(baseMitm, "rules", "mitm.rules")
	if err != nil {
		return err
	}
	baseList.Content = append(baseList.Content, additions...)
	return nil
}

// mergeScalarList unions a list of plain scalars (mitm domain and ports)
// into the base block, keeping the first occurrence of each value.
func mergeScalarList(parent *yaml.Node, key, path string, srcList *yaml.Node, index int) error {
	if srcList.Kind != yaml.SequenceNode {
		return fmt.Errorf("profile %d: %s must be a list", index+1, path)
	}
	baseList, err := listInSection(parent, key, path)
	if err != nil {
		return err
	}
	have := map[string]bool{}
	for _, n := range baseList.Content {
		if n.Kind == yaml.ScalarNode {
			have[n.Value] = true
		}
	}
	for _, n := range srcList.Content {
		if n.Kind != yaml.ScalarNode || n.ShortTag() == "!!null" {
			return fmt.Errorf("profile %d: %s entries must be plain values", index+1, path)
		}
		if have[n.Value] {
			continue
		}
		have[n.Value] = true
		baseList.Content = append(baseList.Content, n)
	}
	return nil
}

func listInSection(parent *yaml.Node, key, path string) (*yaml.Node, error) {
	if v, exists := mappingValue(parent, key); exists {
		if v.Kind == yaml.ScalarNode && v.ShortTag() == "!!null" {
			v.Kind, v.Tag, v.Value, v.Style, v.Content = yaml.SequenceNode, "!!seq", "", 0, nil
		}
		if v.Kind != yaml.SequenceNode || v.Anchor != "" {
			return nil, fmt.Errorf("the first profile's %s is not an editable list", path)
		}
		return v, nil
	}
	seq := &yaml.Node{Kind: yaml.SequenceNode, Tag: "!!seq"}
	parent.Content = append(parent.Content, proxyString(key), seq)
	return seq, nil
}

// baseSequence returns the base document's list for key, converting an
// explicit null or appending the entry when absent.
func (m *profileMerger) baseSequence(key string) (*yaml.Node, error) {
	if v, exists := mappingValue(m.base, key); exists {
		if v.Anchor != "" {
			return nil, fmt.Errorf("the first profile's %s uses a YAML anchor", key)
		}
		if v.Kind == yaml.ScalarNode && v.ShortTag() == "!!null" {
			v.Kind, v.Tag, v.Value, v.Style, v.Content = yaml.SequenceNode, "!!seq", "", 0, nil
		}
		if v.Kind != yaml.SequenceNode {
			return nil, fmt.Errorf("the first profile's %s is not a list", key)
		}
		return v, nil
	}
	seq := &yaml.Node{Kind: yaml.SequenceNode, Tag: "!!seq"}
	m.base.Content = append(m.base.Content, proxyString(key), seq)
	return seq, nil
}

func (m *profileMerger) baseMapping(key string) (*yaml.Node, error) {
	if v, exists := mappingValue(m.base, key); exists {
		if v.Anchor != "" {
			return nil, fmt.Errorf("the first profile's %s uses a YAML anchor", key)
		}
		if v.Kind == yaml.ScalarNode && v.ShortTag() == "!!null" {
			v.Kind, v.Tag, v.Value, v.Style, v.Content = yaml.MappingNode, "!!map", "", 0, nil
		}
		if v.Kind != yaml.MappingNode {
			return nil, fmt.Errorf("the first profile's %s is not a mapping", key)
		}
		return v, nil
	}
	block := &yaml.Node{Kind: yaml.MappingNode, Tag: "!!map"}
	m.base.Content = append(m.base.Content, proxyString(key), block)
	return block, nil
}

func (m *profileMerger) encode() ([]byte, error) {
	var out strings.Builder
	enc := yaml.NewEncoder(&out)
	enc.SetIndent(2)
	if err := enc.Encode(m.base); err != nil {
		return nil, fmt.Errorf("could not encode the merged profile: %w", err)
	}
	if err := enc.Close(); err != nil {
		return nil, fmt.Errorf("could not encode the merged profile: %w", err)
	}
	result := out.String()
	var check yaml.Node
	if err := yaml.Unmarshal([]byte(result), &check); err != nil {
		return nil, fmt.Errorf("the merged profile could not be re-parsed: %w", err)
	}
	return []byte(result), nil
}
