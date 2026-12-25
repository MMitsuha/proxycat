package libmihomo

import (
	"bytes"
	"encoding/binary"
	"io"
	"maps"
	"path/filepath"
	"strings"

	"github.com/klauspost/compress/zstd"
	"github.com/metacubex/mihomo/common/structure"
	"github.com/metacubex/mihomo/config"
	C "github.com/metacubex/mihomo/constant"
	P "github.com/metacubex/mihomo/constant/provider"
	"github.com/metacubex/mihomo/rules/common"
	"github.com/metacubex/mihomo/rules/provider"
	"go.yaml.in/yaml/v3"
)

func (d *ruleTestData) ruleSet(name string, src, noResolve bool) ruleTestCheck {
	check := d.providers[name]
	if check == nil {
		// Guard against cycles through logical expressions in classical lists.
		d.providers[name] = unknownRuleTest("provider")
		check = d.loadProvider(name)
		d.providers[name] = check
	}
	return func(m *C.Metadata) (ok bool, reason string) {
		// The binary trie reader assumes a consistent bitmap. Corrupt local caches
		// must not terminate a test or turn into a match under NOT.
		defer func() {
			if recover() != nil {
				ok, reason = false, "provider"
			}
		}()
		if src {
			copy := *m
			copy.SwapSrcDst()
			m = &copy
		}
		ok, reason = check(m)
		if src && (reason == "dns" || reason == "address") {
			return false, "context"
		}
		if noResolve && reason == "dns" {
			return false, "address"
		}
		return ok, reason
	}
}

type ruleTestStrategy interface {
	Reset()
	Insert(string)
	FinishInsert()
	Count() int
	Match(*C.Metadata, C.RuleMatchHelper) bool
	FromMrs(io.Reader, int) error
}

func (d *ruleTestData) loadProvider(name string) (result ruleTestCheck) {
	missing := unknownRuleTest("provider")
	defer func() {
		if recover() != nil {
			result = missing
		}
	}()
	fields := d.raw.RuleProvider[name]
	if fields == nil {
		return missing
	}
	var schema struct {
		Type     string              `provider:"type"`
		Behavior string              `provider:"behavior"`
		Format   string              `provider:"format,omitempty"`
		Path     string              `provider:"path,omitempty"`
		URL      string              `provider:"url,omitempty"`
		Payload  []string            `provider:"payload,omitempty"`
		Header   map[string][]string `provider:"header,omitempty"`
	}
	decoder := structure.NewDecoder(structure.Option{TagName: "provider", WeaklyTypedInput: true})
	if decoder.Decode(fields, &schema) != nil {
		return missing
	}
	behavior, err := P.ParseBehavior(schema.Behavior)
	if err != nil {
		return missing
	}
	format, err := P.ParseRuleFormat(schema.Format)
	if err != nil {
		return missing
	}
	var data []byte
	switch schema.Type {
	case "inline":
	case "file":
		path := schema.Path
		if filepath.IsAbs(path) {
			path, _ = filepath.Rel(C.Path.HomeDir(), path)
		}
		path = filepath.Clean(path)
		top, _, _ := strings.Cut(path, string(filepath.Separator))
		if !filepath.IsLocal(path) || strings.EqualFold(top, "provider-cache") || strings.EqualFold(top, "proxies") || strings.EqualFold(top, "cache.db") {
			return missing
		}
		data = d.read(path)
	case "http":
		if schema.URL == "" {
			return missing
		}
		// Resolve exactly the runtime cache key on a private copy. Never open
		// the HTTP provider's original, profile-supplied path.
		copy := maps.Clone(fields)
		scopeProviderCaches(&config.RawConfig{RuleProvider: map[string]map[string]any{name: copy}}, d.profileID)
		path, _ := copy["path"].(string)
		if path != schema.Path && filepath.Dir(path) == filepath.Join("provider-cache", "rules") {
			data = d.read(path)
		} else if schema.Path == "" && len(schema.Header) == 0 {
			path, _ = filepath.Rel(C.Path.HomeDir(), C.Path.GetPathByHash("rules", schema.URL))
			data = d.read(path)
		} else {
			return missing
		}
	default:
		return missing
	}
	if data == nil && schema.Type != "inline" && len(schema.Payload) == 0 {
		return missing
	}
	var strategy ruleTestStrategy
	var checks []ruleTestCheck
	switch behavior {
	case P.Domain:
		strategy = provider.NewDomainStrategy()
	case P.IPCIDR:
		strategy = provider.NewIPCidrStrategy()
	}
	if strategy != nil {
		strategy.Reset()
	}
	insert := func(line string) {
		if line == "" {
			return
		}
		if strategy != nil {
			strategy.Insert(line)
			return
		}
		kind, payload, _, params := common.ParseRulePayload(line, false)
		switch kind {
		case "MATCH", "SUB-RULE", "RULE-SET":
			return
		}
		checks = append(checks, newRuleTestCheck(kind, payload, params, 0, d))
	}
	switch {
	case data == nil:
		for _, line := range schema.Payload {
			insert(line)
		}
	case format == P.MrsRule:
		if strategy == nil || !readRuleTestMrs(data, behavior, strategy) {
			return missing
		}
	case format == P.TextRule:
		for line := range bytes.Lines(data) {
			line = bytes.TrimSpace(line)
			if len(line) > 0 && line[0] != '#' && !bytes.HasPrefix(line, []byte("//")) {
				insert(string(line))
			}
		}
	default:
		if !readRuleTestYAML(data, insert) {
			return missing
		}
	}
	if strategy != nil {
		if format != P.MrsRule || data == nil {
			strategy.FinishInsert()
		}
		if strategy.Count() == 0 {
			return missing
		}
		return func(m *C.Metadata) (bool, string) {
			if behavior == P.IPCIDR && !m.DstIP.IsValid() {
				return false, "dns"
			}
			return strategy.Match(m, C.RuleMatchHelper{}), ""
		}
	}
	if len(checks) == 0 {
		return missing
	}
	return func(m *C.Metadata) (bool, string) {
		var unresolved string
		for _, check := range checks {
			ok, reason := check(m)
			if ok {
				return true, ""
			}
			if unresolved == "" || reason == "dns" {
				unresolved = reason
			}
		}
		return false, unresolved
	}
}

// Validate lengths before handing the payload to mihomo. Its readers allocate
// arrays directly from the encoded int64 lengths, even for truncated files.
func readRuleTestMrs(data []byte, behavior P.RuleBehavior, strategy ruleTestStrategy) bool {
	const limit = 32 << 20
	decoder, err := zstd.NewReader(bytes.NewReader(data), zstd.WithDecoderConcurrency(1), zstd.WithDecoderMaxMemory(limit))
	if err != nil {
		return false
	}
	defer decoder.Close()
	buf, err := io.ReadAll(io.LimitReader(decoder, limit+1))
	if err != nil || len(buf) > limit || len(buf) < 21 || !bytes.Equal(buf[:4], provider.MrsMagicBytes[:]) || buf[4] != behavior.Byte() {
		return false
	}
	count := binary.BigEndian.Uint64(buf[5:])
	extra := binary.BigEndian.Uint64(buf[13:])
	if count == 0 || count > 1<<31 || extra > uint64(len(buf)-21) {
		return false
	}
	body := buf[21+extra:]
	if len(body) == 0 || body[0] != 1 {
		return false
	}
	remaining := body[1:]
	widths := []int{32}
	if behavior == P.Domain {
		widths = []int{8, 8, 1}
	}
	for _, width := range widths {
		if len(remaining) < 8 {
			return false
		}
		n := binary.BigEndian.Uint64(remaining)
		remaining = remaining[8:]
		if n == 0 || n > uint64(len(remaining)/width) {
			return false
		}
		remaining = remaining[int(n)*width:]
	}
	return len(remaining) == 0 && strategy.FromMrs(bytes.NewReader(body), int(count)) == nil
}

// Large YAML feeds contain one rule per line. Decode their lists in chunks
// so the YAML syntax tree never grows to the size of an entire subscription.
func readRuleTestYAML(data []byte, insert func(string)) bool {
	if len(data) < 256<<10 {
		var payload provider.RulePayload
		if yaml.Unmarshal(data, &payload) != nil {
			return false
		}
		if payload.Payload == nil {
			payload.Payload = payload.Rules
		}
		for _, line := range payload.Payload {
			insert(line)
		}
		return payload.Payload != nil
	}
	var block bytes.Buffer
	flush := func() bool {
		if block.Len() == 0 {
			return true
		}
		var lines []string
		if yaml.Unmarshal(block.Bytes(), &lines) != nil {
			return false
		}
		for _, line := range lines {
			insert(line)
		}
		block.Reset()
		return true
	}
	found := false
	for line := range bytes.Lines(data) {
		trimmed := bytes.TrimSpace(line)
		if len(trimmed) == 0 || trimmed[0] == '#' {
			continue
		}
		if !found {
			key, _, ok := bytes.Cut(trimmed, []byte(":"))
			found = ok && (string(key) == "payload" || string(key) == "rules")
			continue
		}
		if block.Len() >= 64<<10 && bytes.HasPrefix(trimmed, []byte("- ")) && !flush() {
			return false
		}
		block.Write(line)
	}
	return found && flush()
}
