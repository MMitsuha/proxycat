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
		seenRules:     ruleSet{},
		seenMitmRules: ruleSet{},
	}
	if err := m.seed(roots[0]); err != nil {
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
	seenRules     ruleSet
	seenMitmRules ruleSet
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

func validateMergeFields(mapping *yaml.Node, index int, kind string) error {
	seen := map[string]bool{}
	for i := 0; i+1 < len(mapping.Content); i += 2 {
		key := mapping.Content[i]
		if key.Kind != yaml.ScalarNode {
			return fmt.Errorf("profile %d: the %s contains a complex key", index+1, kind)
		}
		if key.ShortTag() == "!!merge" {
			return inheritedMergeFieldError(index, kind)
		}
		if seen[key.Value] {
			return fmt.Errorf("profile %d: duplicate %s %q", index+1, kind, key.Value)
		}
		seen[key.Value] = true
	}
	return nil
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

func mappingValue(mapping *yaml.Node, key string) *yaml.Node {
	if mapping == nil || mapping.Kind != yaml.MappingNode {
		return nil
	}
	for i := 0; i+1 < len(mapping.Content); i += 2 {
		if mapping.Content[i].Value == key {
			return mapping.Content[i+1]
		}
	}
	return nil
}

// An explicit null contributes nothing, but still occupies its key in the base.
func sectionValue(root *yaml.Node, key string) *yaml.Node {
	v := mappingValue(root, key)
	if v != nil && v.Kind == yaml.ScalarNode && v.ShortTag() == "!!null" {
		return nil
	}
	return v
}

func sourceSequence(root *yaml.Node, key string, index int) (*yaml.Node, error) {
	v := sectionValue(root, key)
	if v != nil && v.Kind != yaml.SequenceNode {
		return nil, fmt.Errorf("profile %d: %s must be a list", index+1, key)
	}
	return v, nil
}

func sourceMapping(root *yaml.Node, key string, index int) (*yaml.Node, error) {
	v := sectionValue(root, key)
	if v != nil && v.Kind != yaml.MappingNode {
		return nil, fmt.Errorf("profile %d: %s must be a mapping", index+1, key)
	}
	return v, nil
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
	name := mappingValue(item, "name")
	if name == nil {
		return "", fmt.Errorf("profile %d: every %s entry needs a name", index+1, section)
	}
	if name.Kind != yaml.ScalarNode || name.ShortTag() == "!!null" || name.Value == "" {
		return "", fmt.Errorf("profile %d: every %s entry needs a non-empty name", index+1, section)
	}
	return name.Value, nil
}

// Routing and MITM rules use separate sets but the same YAML equality.
type ruleSet map[string]bool

func (seen ruleSet) add(item *yaml.Node) (bool, error) {
	out, err := yaml.Marshal(item)
	if err != nil {
		return false, err
	}
	key := string(out)
	if seen[key] {
		return false, nil
	}
	seen[key] = true
	return true, nil
}

func (seen ruleSet) seed(list *yaml.Node) error {
	if list == nil || list.Kind != yaml.SequenceNode {
		return nil
	}
	for _, item := range list.Content {
		if _, err := seen.add(item); err != nil {
			return err
		}
	}
	return nil
}

func (seen ruleSet) additions(list *yaml.Node) ([]*yaml.Node, error) {
	var additions []*yaml.Node
	for _, item := range list.Content {
		fresh, err := seen.add(item)
		if err != nil {
			return nil, err
		}
		if fresh {
			additions = append(additions, item)
		}
	}
	return additions, nil
}

// seed registers the first profile's own entries so later profiles are
// deduplicated against them.
func (m *profileMerger) seed(root *yaml.Node) error {
	const index = 0
	m.base = root
	if err := validateMergeFields(root, index, "top-level document"); err != nil {
		return err
	}
	for _, key := range []string{"proxies", "proxy-groups"} {
		seq, err := sourceSequence(root, key, index)
		if err != nil {
			return err
		}
		if seq == nil {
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
	rules, err := sourceSequence(root, "rules", index)
	if err != nil {
		return err
	}
	if err := m.seenRules.seed(rules); err != nil {
		return err
	}
	return m.seenMitmRules.seed(mappingValue(sectionValue(root, "mitm"), "rules"))
}

func (m *profileMerger) mergeSource(root *yaml.Node, index int, enabledMitm bool) error {
	if err := validateMergeFields(root, index, "top-level document"); err != nil {
		return err
	}
	if err := m.mergeProxies(root, index); err != nil {
		return err
	}
	if err := m.mergeGroups(root, index); err != nil {
		return err
	}
	for _, section := range []string{"proxy-providers", "rule-providers", "sub-rules"} {
		if err := m.mergeNamedMapping(root, index, section); err != nil {
			return err
		}
	}
	if err := m.mergeRules(root, index); err != nil {
		return err
	}
	return m.mergeMitm(root, index, enabledMitm)
}

func (m *profileMerger) mergeProxies(root *yaml.Node, index int) error {
	seq, err := sourceSequence(root, "proxies", index)
	if err != nil || seq == nil {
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
	return m.appendSequence("proxies", additions)
}

func (m *profileMerger) mergeGroups(root *yaml.Node, index int) error {
	seq, err := sourceSequence(root, "proxy-groups", index)
	if err != nil || seq == nil {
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
			if err := validateMergeFields(item, index, "proxy group"); err != nil {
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
	return m.appendSequence("proxy-groups", additions)
}

// Copy only plain member names so aliases from a later document never rebind.
func mergeGroupMembers(existing, incoming *yaml.Node, key string, index int) error {
	src := mappingValue(incoming, key)
	if src == nil || src.ShortTag() == "!!null" {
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

func (m *profileMerger) mergeNamedMapping(root *yaml.Node, index int, section string) error {
	src, err := sourceMapping(root, section, index)
	if err != nil || src == nil {
		return err
	}
	if hasMergeKey(src) {
		return inheritedMergeFieldError(index, section)
	}
	base := sectionValue(m.base, section)
	if hasMergeKey(base) {
		return inheritedMergeFieldError(0, section)
	}
	if err := checkMergeable(src, section, index); err != nil {
		return err
	}

	seen := map[string]bool{}
	if base != nil && base.Kind == yaml.MappingNode {
		for i := 0; i+1 < len(base.Content); i += 2 {
			seen[base.Content[i].Value] = true
		}
	}
	var pairs []*yaml.Node
	for i := 0; i+1 < len(src.Content); i += 2 {
		key, value := src.Content[i], src.Content[i+1]
		if key.Kind != yaml.ScalarNode {
			return fmt.Errorf("profile %d: %s names must be plain strings", index+1, section)
		}
		if seen[key.Value] {
			continue
		}
		seen[key.Value] = true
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

func (m *profileMerger) mergeRules(root *yaml.Node, index int) error {
	seq, err := sourceSequence(root, "rules", index)
	if err != nil || seq == nil {
		return err
	}
	if err := checkMergeable(seq, "rules", index); err != nil {
		return err
	}
	additions, err := m.seenRules.additions(seq)
	if err != nil {
		return err
	}
	return m.appendSequence("rules", additions)
}

func (m *profileMerger) mergeMitm(root *yaml.Node, index int, enabledMitm bool) error {
	src, err := sourceMapping(root, "mitm", index)
	if err != nil || src == nil {
		return err
	}
	if err := checkMergeable(src, "mitm", index); err != nil {
		return err
	}
	if err := validateMergeFields(src, index, "mitm block"); err != nil {
		return err
	}
	var enable bool
	if value := mappingValue(src, "enable"); value != nil {
		if err := value.Decode(&enable); err != nil {
			return fmt.Errorf("profile %d: invalid mitm.enable: %w", index+1, err)
		}
	}
	// A disabled block with no other fields contributes nothing.
	empty := len(src.Content) == 0 || (len(src.Content) == 2 && src.Content[0].Value == "enable")
	if empty && !enable && sectionValue(m.base, "mitm") == nil {
		return nil
	}
	baseMitm, err := m.baseMapping("mitm")
	if err != nil {
		return err
	}
	for i := 0; i+1 < len(src.Content); i += 2 {
		key, value := src.Content[i], src.Content[i+1]
		switch key.Value {
		case "enable":
			// The combined scope supplies the enabled state.
		case "domain", "exclude-domain", "ports":
			if !enabledMitm {
				if err := mergeScalarList(baseMitm, key.Value, "mitm."+key.Value, value, index); err != nil {
					return err
				}
			}
		case "rules":
			if err := m.mergeMitmRules(baseMitm, value, index); err != nil {
				return err
			}
		case "jobs":
			if err := mergeMitmJobs(baseMitm, value, index); err != nil {
				return err
			}
		default:
			if enabledMitm && (key.Value == "encrypted-sni-policy" || key.Value == "auto-quic-fallback") {
				continue
			}
			if mappingValue(baseMitm, key.Value) != nil {
				continue
			}
			baseMitm.Content = append(baseMitm.Content, key, value)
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
	additions, err := m.seenMitmRules.additions(src)
	if err != nil || len(additions) == 0 {
		return err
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

// Reuse explicit nulls in place so their comments survive the merge.
func ensureCollection(parent *yaml.Node, key string, kind yaml.Kind) *yaml.Node {
	value := mappingValue(parent, key)
	if value == nil {
		value = &yaml.Node{}
		parent.Content = append(parent.Content, proxyString(key), value)
	} else if value.Kind != yaml.ScalarNode || value.ShortTag() != "!!null" {
		return value
	}
	tag := "!!seq"
	if kind == yaml.MappingNode {
		tag = "!!map"
	}
	value.Kind, value.Tag, value.Value, value.Style, value.Content = kind, tag, "", 0, nil
	return value
}

func listInSection(parent *yaml.Node, key, path string) (*yaml.Node, error) {
	list := ensureCollection(parent, key, yaml.SequenceNode)
	if list.Kind != yaml.SequenceNode || list.Anchor != "" {
		return nil, fmt.Errorf("the first profile's %s is not an editable list", path)
	}
	return list, nil
}

func (m *profileMerger) appendSequence(key string, additions []*yaml.Node) error {
	if len(additions) == 0 {
		return nil
	}
	list := ensureCollection(m.base, key, yaml.SequenceNode)
	if list.Anchor != "" {
		return fmt.Errorf("the first profile's %s uses a YAML anchor", key)
	}
	if list.Kind != yaml.SequenceNode {
		return fmt.Errorf("the first profile's %s is not a list", key)
	}
	list.Content = append(list.Content, additions...)
	return nil
}

func (m *profileMerger) baseMapping(key string) (*yaml.Node, error) {
	block := ensureCollection(m.base, key, yaml.MappingNode)
	if block.Anchor != "" {
		return nil, fmt.Errorf("the first profile's %s uses a YAML anchor", key)
	}
	if block.Kind != yaml.MappingNode {
		return nil, fmt.Errorf("the first profile's %s is not a mapping", key)
	}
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
	result := []byte(out.String())
	var check yaml.Node
	if err := yaml.Unmarshal(result, &check); err != nil {
		return nil, fmt.Errorf("the merged profile could not be re-parsed: %w", err)
	}
	return result, nil
}
