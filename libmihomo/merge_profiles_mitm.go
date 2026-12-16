package libmihomo

import (
	"errors"
	"fmt"
	"reflect"
	"slices"
	"strings"

	C "github.com/metacubex/mihomo/constant"
	"go.yaml.in/yaml/v3"
)

type mitmScope struct {
	Enable           bool                     `yaml:"enable"`
	Domain           []string                 `yaml:"domain"`
	ExcludeDomain    []string                 `yaml:"exclude-domain"`
	AutoQUICFallback bool                     `yaml:"auto-quic-fallback"`
	Ports            []uint16                 `yaml:"ports"`
	Policy           C.MitmEncryptedSNIPolicy `yaml:"encrypted-sni-policy"`
	Rules            []struct {
		Enabled *bool `yaml:"enabled"`
	} `yaml:"rules"`
}

type mitmPortScope struct {
	allDomains bool
	domains    map[string]bool
	policy     C.MitmEncryptedSNIPolicy
}

var errMergeRuleScope = errors.New("merging would expand the interception scope of mitm.rules")

// IsMergeRuleScopeError lets the app localize a refused rule scope change.
func IsMergeRuleScopeError(err error) bool { return errors.Is(err, errMergeRuleScope) }

func mergedMitmScope(roots []*yaml.Node) (mitmScope, error) {
	var combined mitmScope
	byPort := map[uint16]*mitmPortScope{}
	domains := map[string]bool{}
	allDomains := false
	var quicWithDomains bool
	var fallback mitmScope
	scopes := make([]mitmScope, len(roots))
	disabledBlocks := make([]*yaml.Node, len(roots))
	incompatible := errors.New("the selected profiles' MITM interception scopes cannot be represented by one domain list, port list and encrypted SNI policy")
	for i, root := range roots {
		block := sectionValue(root, "mitm")
		if block == nil {
			continue
		}
		if block.Kind != yaml.MappingNode && !(i == 0 && block.Kind == yaml.AliasNode) {
			return mitmScope{}, fmt.Errorf("profile %d: mitm must be a mapping", i+1)
		}
		if hasMergeKey(block) {
			return mitmScope{}, inheritedMergeFieldError(i, "mitm block")
		}
		var scope mitmScope
		if err := block.Decode(&scope); err != nil {
			return mitmScope{}, fmt.Errorf("profile %d: invalid mitm settings: %w", i+1, err)
		}
		if !scope.Enable {
			disabledBlocks[i] = block
			continue
		}
		if !fallback.Enable {
			fallback = scope
		}
		scopes[i] = scope
		if len(scope.Ports) == 0 {
			continue
		}
		if !combined.Enable {
			combined.ExcludeDomain = scope.ExcludeDomain
			combined.AutoQUICFallback = scope.AutoQUICFallback
		} else if !slices.Equal(combined.ExcludeDomain, scope.ExcludeDomain) {
			return mitmScope{}, errors.New("the selected profiles' MITM interception scopes have different exclude-domain lists")
		}
		if slices.Contains(scope.Ports, uint16(443)) {
			// A port-only block never triggers fallback. Combining it with
			// a narrower opt-in would silently remove the latter's scope.
			if byPort[443] != nil && (combined.AutoQUICFallback != scope.AutoQUICFallback ||
				scope.AutoQUICFallback && quicWithDomains != (len(scope.Domain) != 0)) {
				return mitmScope{}, errors.New("the selected profiles' MITM interception scopes require different QUIC fallback settings")
			}
			combined.AutoQUICFallback = scope.AutoQUICFallback
			quicWithDomains = len(scope.Domain) != 0
		}
		combined.Enable = true
		policy := scope.Policy
		if len(scope.Domain) == 0 {
			allDomains = true
			if len(scope.ExcludeDomain) == 0 {
				policy = C.MitmEncryptedSNIMitm
			}
		}
		for _, selector := range scope.Domain {
			if !domains[selector] {
				domains[selector] = true
				combined.Domain = append(combined.Domain, selector)
			}
		}
		for _, port := range scope.Ports {
			current, ok := byPort[port]
			if !ok {
				current = &mitmPortScope{domains: map[string]bool{}}
				byPort[port] = current
				combined.Ports = append(combined.Ports, port)
			}
			if policy != C.MitmEncryptedSNISkip {
				if current.policy != C.MitmEncryptedSNISkip && current.policy != policy {
					return mitmScope{}, incompatible
				}
				current.policy = policy
			}
			if len(scope.Domain) == 0 {
				current.allDomains = true
			}
			for _, selector := range scope.Domain {
				current.domains[selector] = true
			}
		}
	}
	if fallback.Enable {
		for i, block := range disabledBlocks {
			if block != nil {
				if err := checkDisabledMitmEntries(block, i); err != nil {
					return mitmScope{}, err
				}
			}
		}
	}
	if !combined.Enable {
		return fallback, nil
	}

	// A single MITM block applies exactly the same domain selectors and
	// encrypted SNI policy to each port. Compare selector sets conservatively:
	// provider-backed and wildcard selectors can overlap in general.
	combined.Policy = byPort[combined.Ports[0]].policy
	for _, scope := range byPort {
		if scope.allDomains != allDomains || (!allDomains && len(scope.domains) != len(domains)) || scope.policy != combined.Policy {
			return mitmScope{}, incompatible
		}
	}
	if allDomains {
		combined.Domain = nil
		if len(combined.ExcludeDomain) == 0 {
			combined.Policy = fallback.Policy
		}
	}
	// The output has one rule list. Even a URL that looks host-specific
	// can be an unanchored regexp, so never infer a narrower rule scope.
	for i, scope := range scopes {
		for _, rule := range scope.Rules {
			if rule.Enabled != nil && !*rule.Enabled {
				continue
			}
			if !coversMitmSelectors(scope.Ports, combined.Ports) ||
				(len(scope.Domain) > 0 && (allDomains || !coversMitmSelectors(scope.Domain, combined.Domain))) ||
				(scope.Policy != combined.Policy && (!allDomains || len(scope.ExcludeDomain) > 0)) {
				return mitmScope{}, fmt.Errorf("profile %d: %w", i+1, errMergeRuleScope)
			}
			break
		}
	}
	if err := checkMitmScopeProviders(roots, scopes, allDomains); err != nil {
		return mitmScope{}, err
	}
	return combined, nil
}

func coversMitmSelectors[T comparable](source, combined []T) bool {
	have := make(map[T]bool, len(source))
	for _, item := range source {
		have[item] = true
	}
	for _, item := range combined {
		if !have[item] {
			return false
		}
	}
	return true
}

func checkDisabledMitmEntries(block *yaml.Node, index int) error {
	type entry struct {
		Enabled *bool `yaml:"enabled"`
	}
	var activity struct {
		Rules []entry `yaml:"rules"`
		Jobs  []entry `yaml:"jobs"`
	}
	if err := block.Decode(&activity); err != nil {
		return fmt.Errorf("profile %d: invalid MITM rules or jobs: %w", index+1, err)
	}
	for _, section := range []struct {
		name    string
		entries []entry
	}{{"rules", activity.Rules}, {"jobs", activity.Jobs}} {
		for row, entry := range section.entries {
			if entry.Enabled == nil || *entry.Enabled {
				return fmt.Errorf("profile %d: merging would activate mitm.%s[%d] from a disabled MITM profile", index+1, section.name, row)
			}
		}
	}
	return nil
}

func checkMitmScopeProviders(roots []*yaml.Node, scopes []mitmScope, allDomains bool) error {
	for i, scope := range scopes {
		if len(scope.Ports) == 0 {
			continue
		}
		selectors := scope.ExcludeDomain
		if !allDomains {
			selectors = slices.Concat(selectors, scope.Domain)
		}
		for _, selector := range selectors {
			kind, names, _ := strings.Cut(selector, ":")
			if !strings.EqualFold(kind, "rule-set") {
				continue
			}
			names, _, _ = strings.Cut(names, ":")
			for name := range strings.SplitSeq(names, ",") {
				source, _ := mappingValue(sectionValue(roots[i], "rule-providers"), name)
				for _, earlier := range roots[:i] {
					previous, exists := mappingValue(sectionValue(earlier, "rule-providers"), name)
					if !exists {
						continue
					}
					// Named merging keeps the first definition across profiles.
					var previousValue, sourceValue any
					if source == nil || source.Decode(&sourceValue) != nil || previous.Decode(&previousValue) != nil ||
						!reflect.DeepEqual(sourceValue, previousValue) {
						return fmt.Errorf("profile %d: the MITM interception scope references rule provider %q with a different earlier definition", i+1, name)
					}
					break
				}
			}
		}
	}
	return nil
}

func (m *profileMerger) applyMitmScope(scope mitmScope) error {
	block := sectionValue(m.base, "mitm")
	var existing mitmScope
	if block != nil {
		if err := block.Decode(&existing); err != nil {
			return fmt.Errorf("the first profile's mitm settings are invalid: %w", err)
		}
	}
	for _, field := range []struct {
		key       string
		value     any
		unchanged bool
	}{
		{"enable", scope.Enable, existing.Enable == scope.Enable},
		{"domain", scope.Domain, slices.Equal(existing.Domain, scope.Domain)},
		{"exclude-domain", scope.ExcludeDomain, slices.Equal(existing.ExcludeDomain, scope.ExcludeDomain)},
		{"auto-quic-fallback", scope.AutoQUICFallback, existing.AutoQUICFallback == scope.AutoQUICFallback},
		{"ports", scope.Ports, slices.Equal(existing.Ports, scope.Ports)},
		{"encrypted-sni-policy", scope.Policy, existing.Policy == scope.Policy},
	} {
		if field.unchanged {
			continue
		}
		block, err := m.baseMapping("mitm")
		if err != nil {
			return err
		}
		var replacement yaml.Node
		if err := replacement.Encode(field.value); err != nil {
			return fmt.Errorf("could not encode mitm.%s: %w", field.key, err)
		}
		current, exists := mappingValue(block, field.key)
		if !exists {
			block.Content = append(block.Content, proxyString(field.key), &replacement)
			continue
		}
		if err := checkMergeable(current, "mitm."+field.key, 0); err != nil {
			return err
		}
		if replacement.Kind == yaml.SequenceNode && current.Kind == yaml.SequenceNode {
			replacement.Style = current.Style
			for i, value := range replacement.Content {
				for _, previous := range current.Content {
					if previous.Kind == value.Kind && previous.Value == value.Value {
						replacement.Content[i] = previous
						break
					}
				}
			}
		}
		replacement.HeadComment, replacement.LineComment, replacement.FootComment = current.HeadComment, current.LineComment, current.FootComment
		*current = replacement
	}
	return nil
}
