package libmihomo

import (
	"bytes"
	"crypto/sha256"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"regexp"
	"slices"
	"strings"

	"github.com/metacubex/mihomo/config"
	C "github.com/metacubex/mihomo/constant"
	"github.com/metacubex/mihomo/rewrite"
	"go.yaml.in/yaml/v3"
)

const maxModuleCatalog = 8 << 20

type moduleInput struct {
	fromCatalog  bool                       // Cache-only load, without a resource discovery pass.
	ID           string                     `json:"id"`
	Enabled      bool                       `json:"enabled"`
	Source       string                     `json:"source"`
	URL          string                     `json:"url"`
	Values       map[string]string          `json:"values"`
	Scripts      map[string]string          `json:"scripts"`
	ScriptRefs   map[string]moduleScriptRef `json:"scriptRefs"`
	Files        map[string][]byte          `json:"files"`
	AllowPolicy  bool                       `json:"allowPolicy"`
	AllowControl bool                       `json:"allowControl"`
	NetworkHosts []string                   `json:"networkHosts"`
	AutoQUIC     bool                       `json:"autoQUIC"`
}

type moduleScriptRef struct {
	Index int    `json:"index"`
	URL   string `json:"url"`
}

type moduleParameter struct {
	Key     string   `json:"key" yaml:"key"`
	Title   string   `json:"title" yaml:"title"`
	Default string   `json:"default" yaml:"default"`
	Kind    string   `json:"kind" yaml:"kind"`
	Choices []string `json:"choices" yaml:"choices"`
}

type moduleOutput struct {
	Impact      *moduleImpact     `json:"impact,omitempty"`
	Bypass      []string          `json:"-"`
	ExtraScopes []modulePortScope `json:"-"`
	Routes      moduleRoutes      `json:"-"`
	ScopeKey    string            `json:"scopeKey"`
	Panels      []modulePanel     `json:"panels"`
	FileURLs    []string          `json:"fileURLs"`
	Name        string            `json:"name"`
	Format      string            `json:"format"`
	Description string            `json:"description"`
	YAML        string            `json:"yaml,omitempty"`
	Parameters  []moduleParameter `json:"parameters"`
	Warnings    []string          `json:"warnings"`
	ScriptURLs  []string          `json:"scriptURLs"`
	Error       string            `json:"error"`
}

// CompileModule is an offline preview. The extension recompiles the same
// source and cached resources, never trusting a serialized executable plan.
func CompileModule(inputJSON string) string {
	var input moduleInput
	var output moduleOutput
	if len(inputJSON) > maxModuleCatalog || json.Unmarshal([]byte(inputJSON), &input) != nil {
		output.Error = "Invalid module record"
	} else if err := input.resolveScripts(map[int]moduleInput{0: input}); err != nil {
		output.Error = err.Error()
	} else {
		result, modules, err := compileModule(input)
		output = result
		if err == nil {
			err = new(config.Config).ApplyMitmModules(modules)
			output.ScopeKey = moduleScopeKey(modules, input, output)
			if err == nil {
				output.Impact = describeModuleImpact(modules, output.Routes)
			}
		}
		if err != nil {
			output.Error = err.Error()
		}
	}
	output.Parameters = nonNilSlice(output.Parameters)
	output.Warnings = nonNilSlice(output.Warnings)
	output.ScriptURLs = nonNilSlice(output.ScriptURLs)
	output.FileURLs = nonNilSlice(output.FileURLs)
	output.Panels = nonNilSlice(output.Panels)
	for i := range output.Parameters {
		output.Parameters[i].Choices = nonNilSlice(output.Parameters[i].Choices)
	}
	data, _ := json.Marshal(output)
	return string(data)
}

func missingModuleResource(input moduleInput, output moduleOutput) string {
	for _, address := range output.ScriptURLs {
		if input.Scripts[address] == "" {
			return "script"
		}
	}
	for _, address := range output.FileURLs {
		if _, ok := input.Files[address]; !ok {
			return "file"
		}
	}
	return ""
}

func (in *moduleInput) resolveScripts(owners map[int]moduleInput) error {
	if len(in.Scripts)+len(in.ScriptRefs) > 64 {
		return errors.New("too many script resources")
	}
	if len(in.ScriptRefs) > 0 && in.Scripts == nil {
		in.Scripts = make(map[string]string)
	}
	for address, ref := range in.ScriptRefs {
		owner, ok := owners[ref.Index]
		if _, exists := in.Scripts[address]; !ok || ref.URL == "" || exists {
			return errors.New("invalid cached script reference")
		}
		if _, indirect := owner.ScriptRefs[ref.URL]; indirect {
			return errors.New("indirect cached script reference")
		}
		source := owner.Scripts[ref.URL]
		if source == "" {
			return errors.New("missing cached script body")
		}
		in.Scripts[address] = source
	}
	return nil
}

// ValidateModuleRoutes checks the same enabled policy entries, in the same
// order, as the tunnel. Non-policy records can still own shared scripts.
func ValidateModuleRoutes(catalog []byte) error {
	_, err := decodeModuleCatalog(bytes.NewReader(catalog), nil)
	return err
}

func loadModuleCatalog(path string, raw *config.RawConfig, profileBytes int) ([]config.RawMitm, error) {
	guard := activeReloadGuard()
	var providers int64
	if guard != nil {
		providers = cachedProviderBytes(raw)
		if err := guard.check(int64(profileBytes), providers); err != nil {
			return nil, err
		}
	}
	if path == "" {
		return nil, nil
	}
	file, err := os.Open(path)
	if errors.Is(err, os.ErrNotExist) {
		return nil, nil
	}
	if err != nil {
		return nil, fmt.Errorf("open modules: %w", err)
	}
	defer file.Close()
	info, err := file.Stat()
	if err != nil {
		return nil, fmt.Errorf("read modules: %w", err)
	}
	if !info.Mode().IsRegular() || info.Size() > maxModuleCatalog {
		return nil, errors.New("invalid module catalog")
	}
	if guard != nil {
		// Imported modules expand into YAML and compiled scripts. Charge the
		// same per-byte allowance as profile YAML, on the descriptor we read.
		if err := guard.check(int64(profileBytes)+info.Size(), providers); err != nil {
			return nil, err
		}
	}
	return decodeModuleCatalog(file, raw)
}

func decodeModuleCatalog(source io.Reader, raw *config.RawConfig) ([]config.RawMitm, error) {
	invalid := errors.New("invalid module catalog")
	reader := &io.LimitedReader{R: source, N: maxModuleCatalog + 1}
	dec := json.NewDecoder(reader)
	if token, err := dec.Token(); err != nil || token != json.Delim('[') {
		return nil, invalid
	}
	// References can point to the current or an earlier record, including
	// disabled owners. Keep only script maps, not sources or decoded files.
	owners := make(map[int]moduleInput)
	var modules []config.RawMitm
	var routes moduleRoutes
	for i := 0; dec.More(); i++ {
		var record moduleInput
		if err := dec.Decode(&record); err != nil {
			return nil, invalid
		}
		if len(record.Scripts) != 0 {
			owners[i] = moduleInput{Scripts: record.Scripts, ScriptRefs: record.ScriptRefs}
		}
		if !record.Enabled || (raw == nil && !record.AllowPolicy) {
			continue
		}
		if err := record.resolveScripts(owners); err != nil {
			return nil, fmt.Errorf("module %d: %w", i+1, err)
		}
		record.fromCatalog = true
		result, scopes, err := compileModule(record)
		if err != nil {
			return nil, fmt.Errorf("module %d: %w", i+1, err)
		}
		switch missingModuleResource(record, result) {
		case "script":
			return nil, fmt.Errorf("module %d: missing script", i+1)
		case "file":
			return nil, fmt.Errorf("module %d: missing resource", i+1)
		}
		if err := routes.append(result.Routes); err != nil {
			return nil, fmt.Errorf("module %d: %w", i+1, err)
		}
		if raw != nil {
			modules = append(modules, scopes...)
		}
	}
	if token, err := dec.Token(); err != nil || token != json.Delim(']') {
		return nil, invalid
	}
	if _, err := dec.Token(); err != io.EOF || reader.N == 0 {
		return nil, invalid
	}
	if raw != nil {
		routes.apply(raw)
	}
	return modules, nil
}

type nativeModule struct {
	Panels      []modulePanel     `yaml:"panels"`
	Name        string            `yaml:"name"`
	Description string            `yaml:"description"`
	Parameters  []moduleParameter `yaml:"parameters"`
	Mitm        yaml.Node         `yaml:"mitm"`
}

func compileModule(input moduleInput) (moduleOutput, []config.RawMitm, error) {
	var out moduleOutput
	if len(input.Source) > 2<<20 || strings.TrimSpace(input.Source) == "" {
		return out, nil, errors.New("invalid module source size")
	}
	if err := rewrite.ValidateScriptNetworkHosts(input.NetworkHosts); err != nil {
		return out, nil, err
	}
	var native nativeModule
	var blocks struct {
		Mitm *config.RawMitm `yaml:"mitm"`
		HTTP *config.RawMitm `yaml:"mitm-http"`
	}
	if err := yaml.Unmarshal([]byte(input.Source), &native); err == nil && (native.Mitm.Kind != 0 || len(native.Panels) > 0) {
		out = moduleOutput{Name: native.Name, Description: native.Description, Format: "ProxyCat", Parameters: native.Parameters, Panels: native.Panels}
		if err := expandModuleParameters(&native.Mitm, out.Parameters, input.Values); err != nil {
			return out, nil, err
		}
		if native.Mitm.Kind != 0 {
			blocks.Mitm = &config.RawMitm{}
			if err := native.Mitm.Decode(blocks.Mitm); err != nil {
				return out, nil, err
			}
		}
	} else {
		var err error
		out, err = parseExternalModule(input)
		if err != nil {
			return out, nil, err
		}
		if len(out.YAML) > maxModuleCatalog {
			return out, nil, errors.New("module expands beyond size limit")
		}
		if err := yaml.Unmarshal([]byte(out.YAML), &blocks); err != nil {
			return out, nil, err
		}
	}
	var scopes []config.RawMitm
	if len(out.Bypass) > 0 {
		scopes = append(scopes, config.RawMitm{Enable: true, Bypass: out.Bypass})
	}
	if err := linkModulePanels(&out, blocks.Mitm, input.Scripts); err != nil {
		return out, nil, err
	}
	for _, m := range []*config.RawMitm{blocks.Mitm, blocks.HTTP} {
		if m == nil {
			continue
		}
		if len(m.Rules) == 0 && len(m.Jobs) == 0 {
			return out, nil, errors.New("module has no rules or jobs")
		}
		if len(m.Rules) > 4096 || len(m.Jobs) > 128 || len(m.Ports) > 256 || len(out.Name) > 1024 {
			return out, nil, errors.New("module exceeds the rule, job, port or name limit")
		}
		// The catalog switch controls all scopes. A module may never opt an
		// unknown ECH host into interception or grant its own scripts access.
		m.Enable = true
		m.HTTPOnly = m == blocks.HTTP
		if input.AllowPolicy {
			m.PolicyModule = input.ID
			m.AllowControl = input.AllowControl
		}
		m.EncryptedSNIPolicy = C.MitmEncryptedSNISkip
		m.AutoQUICFallback = input.AutoQUIC
		if len(m.Rules) != 0 {
			if len(m.Ports) == 0 {
				m.Ports = []uint16{443}
			}
			if out.Format != "ProxyCat" {
				applyModulePorts(m, out.ExtraScopes)
			}
			if len(m.Domain) == 0 || slices.Contains(m.Ports, 0) {
				return out, nil, errors.New("invalid MITM scope: expected domains and nonzero ports")
			}
		}
		for i := range m.Rules {
			r := &m.Rules[i]
			r.ModuleID = input.ID
			if strings.TrimSpace(r.Url) == "" {
				return out, nil, fmt.Errorf("mitm.rules[%d].url: required", i)
			}
			if r.Script != "" {
				r.NetworkHosts = input.NetworkHosts
			}
		}
		for i := range m.Jobs {
			m.Jobs[i].NetworkHosts = input.NetworkHosts
			m.Jobs[i].ModuleID = input.ID
			m.Jobs[i].RawName = strings.TrimSpace(m.Jobs[i].Name)
			if out.Name != "" && strings.TrimSpace(m.Jobs[i].Name) != "" {
				m.Jobs[i].Name = out.Name + ": " + m.Jobs[i].Name
			}
		}
		scopes = append(scopes, *m)
	}
	if len(scopes) == 0 && len(out.ScriptURLs)+len(out.FileURLs)+len(out.Panels) == 0 && !out.Routes.hasPolicy() {
		return out, nil, errors.New("module has no supported actions")
	}
	return out, scopes, nil
}

// Automatic refresh may update content, but not expand scope or introduce
// another trigger. Only hash what affects authorization, never script source.
func moduleScopeKey(scopes []config.RawMitm, input moduleInput, output moduleOutput) string {
	h := sha256.New()
	enc := json.NewEncoder(h)
	_ = enc.Encode([]any{input.NetworkHosts, input.AllowPolicy, input.AllowControl, input.AutoQUIC})
	_ = enc.Encode([]any{output.Routes.rules, output.Routes.hosts})
	// Preserve the existing digest for catalogs using only fixed ports.
	if len(output.Routes.pre) > 0 {
		_ = enc.Encode(output.Routes.pre)
	}
	for _, p := range output.Panels {
		_ = enc.Encode([]any{p.Job, p.Interval})
	}
	for _, s := range scopes {
		_ = enc.Encode([]any{s.Domain, s.ExcludeDomain, s.Ports, s.AdditionalScopes, s.HTTPOnly})
		if s.AllPorts || len(s.Bypass) > 0 {
			_ = enc.Encode([]any{s.AllPorts, s.Bypass})
		}
		for _, j := range s.Jobs {
			_ = enc.Encode([]any{j.Kind, j.Event, j.Cron, j.Enabled})
		}
	}
	return fmt.Sprintf("%x", h.Sum(nil))
}

var moduleKey = regexp.MustCompile(`^[a-zA-Z0-9_.-]{1,80}$`)
var moduleToken = regexp.MustCompile(`\{\{[a-zA-Z0-9_.-]{1,80}\}\}`)

// Substitute scalar values after parsing, so punctuation in a parameter
// cannot add YAML keys or turn a rule into another document.
func expandModuleParameters(node *yaml.Node, params []moduleParameter, provided map[string]string) error {
	if len(params) == 0 {
		return nil
	}
	values := make(map[string]string)
	if len(params) > 128 {
		return errors.New("too many module parameters")
	}
	for i := range params {
		p := &params[i]
		if _, exists := values[p.Key]; exists || !moduleKey.MatchString(p.Key) {
			return fmt.Errorf("invalid or duplicate parameter: %s", p.Key)
		}
		if p.Title == "" {
			p.Title = p.Key
		}
		if p.Kind == "" {
			p.Kind = "text"
		}
		if p.Kind == "toggle" && p.Default == "" {
			p.Default = "false"
		}
		if p.Kind == "choice" && p.Default == "" && len(p.Choices) > 0 {
			p.Default = p.Choices[0]
		}
		value, ok := provided[p.Key]
		if !ok {
			value = p.Default
		}
		if len(value) > 4096 {
			return fmt.Errorf("parameter %s exceeds 4096 bytes", p.Key)
		}
		switch p.Kind {
		case "choice":
			if !slices.Contains(p.Choices, value) {
				return fmt.Errorf("invalid choice for %s", p.Key)
			}
		case "toggle":
			if value != "true" && value != "false" {
				return fmt.Errorf("invalid toggle for %s", p.Key)
			}
		case "text":
		default:
			return fmt.Errorf("invalid parameter kind: %s", p.Kind)
		}
		values[p.Key] = value
	}
	var expanded int
	var visit func(*yaml.Node, string) error
	visit = func(n *yaml.Node, field string) error {
		if n.Kind == yaml.ScalarNode && strings.Contains(n.Value, "{{") {
			n.Value = moduleToken.ReplaceAllStringFunc(n.Value, func(token string) string {
				value, ok := values[token[2:len(token)-2]]
				if !ok {
					return token
				}
				expanded += len(value)
				if expanded > maxModuleCatalog {
					return ""
				}
				return value
			})
			if expanded > maxModuleCatalog {
				return errors.New("expanded module too large")
			}
			// Template placeholders are quoted in YAML. Decode typed fields as
			// their declared type, without re-parsing the expanded text as YAML.
			switch field {
			case "enabled", "enable", "auto-quic-fallback":
				if n.Value == "true" || n.Value == "false" {
					n.Tag = "!!bool"
				}
			case "ports", "status":
				n.Tag = "!!int"
			}
		}
		for i, v := range n.Content {
			key := field
			if n.Kind == yaml.MappingNode {
				if i%2 == 0 {
					continue
				}
				key = n.Content[i-1].Value
			}
			if err := visit(v, key); err != nil {
				return err
			}
		}
		return nil
	}
	return visit(node, "")
}
