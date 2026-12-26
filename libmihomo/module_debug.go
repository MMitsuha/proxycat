package libmihomo

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"net/url"
	"reflect"
	"regexp"
	"strings"
	"time"

	"github.com/metacubex/mihomo/config"
	C "github.com/metacubex/mihomo/constant"
	"golang.org/x/net/http/httpguts"
)

const (
	debugBodyLimit   = 128 << 10
	debugHeaderLimit = 16 << 10
	debugURLLimit    = 8 << 10
)

// Only the host can submit a sample. No tunnel, traffic log, module store,
// profile, or process-wide capture callback participates in a debug run.
type moduleDebugSample struct {
	URL, Method, Pattern            string
	RequestHeaders, ResponseHeaders string
	RequestBody, ResponseBody       string
	Status                          int
}

type debugMessage struct {
	URL     string      `json:"url,omitempty"`
	Method  string      `json:"method,omitempty"`
	Status  int         `json:"status,omitempty"`
	Headers http.Header `json:"headers"`
	Body    string      `json:"body"`
}

type debugExchange struct {
	Request  debugMessage `json:"request"`
	Response debugMessage `json:"response"`
}

type debugMatch struct {
	Index     int     `json:"index"`
	Phase     string  `json:"phase"`
	Pattern   string  `json:"pattern"`
	Action    string  `json:"action"`
	Changed   bool    `json:"changed"`
	ElapsedMS float64 `json:"elapsedMS"`
}

type moduleDebugResult struct {
	Before           *debugExchange `json:"before,omitempty"`
	After            *debugExchange `json:"after,omitempty"`
	PatternMatched   *bool          `json:"patternMatched,omitempty"`
	InScope          bool           `json:"inScope"`
	LocalReply       bool           `json:"localReply"`
	Checked          int            `json:"checked"`
	ConditionsMissed int            `json:"conditionsMissed"`
	Matches          []debugMatch   `json:"matches"`
	Logs             []string       `json:"logs"`
	Warnings         []string       `json:"warnings"`
	ElapsedMS        float64        `json:"elapsedMS"`
	Error            string         `json:"error"`
}

var debugSlot = make(chan struct{}, 1)

// DebugModule compiles a private snapshot and applies it to a synthetic
// exchange. Even a fully authorized, enabled catalog record gets no grants.
func DebugModule(inputJSON string) string {
	start := time.Now()
	result := moduleDebugResult{Matches: []debugMatch{}, Logs: []string{}, Warnings: []string{}}
	select {
	case debugSlot <- struct{}{}:
		defer func() { <-debugSlot }()
		ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
		defer cancel()
		err := result.run(ctx, inputJSON)
		if ctx.Err() != nil {
			result.Error = "The offline test timed out."
		} else if err != nil {
			result.Error = err.Error()
		}
	default:
		result.Error = "Another offline test is running."
	}
	result.ElapsedMS = float64(time.Since(start).Microseconds()) / 1000
	out, _ := json.Marshal(result)
	return string(out)
}

func (r *moduleDebugResult) run(ctx context.Context, data string) error {
	var in struct {
		Module moduleInput
		Sample moduleDebugSample
	}
	if len(data) > maxModuleCatalog+(1<<20) || json.Unmarshal([]byte(data), &in) != nil {
		return errors.New("Invalid or oversized module sample.")
	}
	s := in.Sample
	u, port, err := debugURL(s.URL)
	if err != nil {
		return err
	}
	if err := validateDebugMethodStatus(s.Method, s.Status); err != nil {
		return err
	}
	if len(s.RequestBody) > debugBodyLimit || len(s.ResponseBody) > debugBodyLimit {
		return errors.New("Each sample body is limited to 128 KiB.")
	}
	if debugSecretText.MatchString(s.RequestBody) || debugSecretText.MatchString(s.ResponseBody) {
		return errDebugSecret
	}
	req, err := debugHeaders(s.RequestHeaders)
	if err != nil {
		return err
	}
	res, err := debugHeaders(s.ResponseHeaders)
	if err != nil {
		return err
	}
	if s.Pattern != "" {
		ok, err := debugPattern(ctx, s.Pattern, u.String())
		if err != nil {
			return err
		}
		r.PatternMatched = &ok
	}

	cfg, scopes, err := r.compileOfflineModule(in.Module)
	if err != nil {
		return err
	}
	r.Before = &debugExchange{
		Request:  debugMessage{URL: u.String(), Method: s.Method, Headers: req, Body: s.RequestBody},
		Response: debugMessage{Status: s.Status, Headers: res, Body: s.ResponseBody},
	}
	after := *r.Before
	after.Request.Headers = req.Clone()
	after.Response.Headers = res.Clone()
	r.After = &after

	selected := r.selectDebugRules(cfg, scopes, u, port)
	return r.executeDebugRules(ctx, selected)
}

func (r *moduleDebugResult) compileOfflineModule(raw moduleInput) (*config.Config, []config.RawMitm, error) {
	// Whitelist compiler inputs. The supplied values are temporary test
	// overrides, never the saved module's parameter values.
	module := moduleInput{
		Source: raw.Source, ID: "offline-debug", URL: raw.URL,
		Values: raw.Values, Scripts: raw.Scripts, Files: raw.Files, ScriptRefs: raw.ScriptRefs,
	}
	if err := module.resolveScripts(map[int]moduleInput{0: module}); err != nil {
		return nil, nil, err
	}
	output, scopes, err := compileModule(module)
	if err != nil {
		return nil, nil, fmt.Errorf("module: %w", err)
	}
	switch missingModuleResource(module, output) {
	case "script":
		return nil, nil, errors.New("A required script is not cached. Offline tests cannot download it.")
	case "file":
		return nil, nil, errors.New("A required file is not cached. Offline tests cannot download it.")
	}
	r.Warnings = append(r.Warnings, output.Warnings...)
	// Geosite matchers may load external data during config parsing. Jobs
	// and panels must never be registered, scheduled, or run by the preview.
	ruleCount := 0
	for i := range scopes {
		m := &scopes[i]
		if !debugDomains(m.Domain, m.ExcludeDomain, m.Bypass) {
			return nil, nil, errors.New("External domain lists are unavailable offline.")
		}
		for _, extra := range m.AdditionalScopes {
			if !debugDomains(extra.Domains, extra.Exclude) {
				return nil, nil, errors.New("External domain lists are unavailable offline.")
			}
		}
		if len(m.Jobs) != 0 {
			r.Warnings = append(r.Warnings, "Jobs and panels are skipped in offline tests.")
			m.Jobs = nil
		}
		ruleCount += len(m.Rules)
	}
	if ruleCount == 0 {
		return nil, nil, errors.New("This module has no HTTP rules to test.")
	}
	if ruleCount > 1024 {
		return nil, nil, errors.New("Offline tests support up to 1024 HTTP rules.")
	}
	cfg := new(config.Config)
	if err := cfg.ApplyMitmModules(scopes); err != nil {
		return nil, nil, err
	}
	return cfg, scopes, nil
}

// An additional port scope shares its parent's compiled rule list.
// Select each parent once, preserving order across request/response.
func (r *moduleDebugResult) selectDebugRules(cfg *config.Config, scopes []config.RawMitm, u *url.URL, port uint16) []debugRule {
	var selected []debugRule
	layers := cfg.Mitm.Layers
	for _, scope := range scopes {
		if len(scope.Rules) == 0 {
			continue
		}
		n := 1 + len(scope.AdditionalScopes)
		for _, layer := range layers[:n] {
			if (!layer.HTTPOnly || u.Scheme == "http") && layer.ShouldHandle(port) &&
				cfg.Mitm.ShouldHandleDomain(u.Hostname()) && layer.ShouldHandleDomain(u.Hostname()) {
				r.InScope = true
				// Compiled objects expose URL and payload operations. Keep
				// their corresponding source metadata for conditions and JS.
				for _, phase := range []string{"request", "response"} {
					search := layer.Rules.SearchInRequest
					if phase == "response" {
						search = layer.Rules.SearchInResponse
					}
					i := 0
					search(func(compiled C.Rewrite) bool {
						for i < len(scope.Rules) {
							raw := scope.Rules[i]
							i++
							if (raw.Enabled == nil || *raw.Enabled) && raw.Action == compiled.RuleType() {
								selected = append(selected, debugRule{i, phase, raw, compiled})
								break
							}
						}
						return false
					})
				}
				break
			}
		}
		layers = layers[n:]
	}
	return selected
}

func (r *moduleDebugResult) executeDebugRules(ctx context.Context, selected []debugRule) error {
	for _, phase := range []string{"request", "response"} {
		for _, rule := range selected {
			if rule.phase != phase {
				continue
			}
			if err := ctx.Err(); err != nil {
				return err
			}
			start := time.Now()
			r.Checked++
			match, err := rule.compiled.URLRegx().FindStringMatch(r.After.Request.URL)
			if err != nil {
				return errors.New("URL pattern matching timed out.")
			}
			if match == nil {
				continue
			}
			if ok, err := rule.conditions(ctx, r.After); err != nil {
				return err
			} else if !ok {
				r.ConditionsMissed++
				continue
			}
			if len(r.Matches) >= 64 {
				return errors.New("Offline tests stop after 64 matches.")
			}
			var groups []string
			for _, g := range match.Groups() {
				groups = append(groups, g.String())
			}
			next := *r.After
			next.Request.Headers = next.Request.Headers.Clone()
			next.Response.Headers = next.Response.Headers.Clone()
			local, err := rule.apply(ctx, &next, groups, &r.Logs)
			if err == nil {
				err = next.validate(r.After)
			}
			r.Matches = append(r.Matches, debugMatch{
				Index: rule.index, Phase: phase, Pattern: rule.raw.Url, Action: rule.raw.Action.String(),
				Changed:   err == nil && !reflect.DeepEqual(next, *r.After),
				ElapsedMS: float64(time.Since(start).Microseconds()) / 1000,
			})
			if err != nil {
				return err
			}
			r.After = &next
			if local {
				r.LocalReply = true
				return nil
			}
			if !rule.raw.Continue {
				break
			}
		}
	}
	return nil
}

func debugDomains(groups ...[]string) bool {
	for _, group := range groups {
		for _, name := range group {
			key, _, _ := strings.Cut(strings.ToLower(strings.TrimSpace(name)), ":")
			if key == "geosite" || key == "rule-set" {
				return false
			}
		}
	}
	return true
}

func debugMethod(method string) bool {
	switch method {
	case "GET", "POST", "PUT", "PATCH", "DELETE", "HEAD", "OPTIONS":
		return true
	}
	return false
}

func validateDebugMethodStatus(method string, status int) error {
	if !debugMethod(method) || status < 200 || status > 599 {
		return errors.New("Check the HTTP method and response status.")
	}
	return nil
}

// Catch common accidental pastes in URLs, headers, JSON and form bodies.
// This is a guardrail for synthetic input, not a general secret detector.
const debugSecretName = `(?:cookie|set-cookie|authorization|proxy-authorization|(?:x[-_])?(?:(?:access|refresh|auth|id)[-_]?)?token|(?:x[-_])?api[-_]?key|password|secret|session(?:id)?)`

var debugSecretKey = regexp.MustCompile(`(?i)^` + debugSecretName + `$`)
var debugSecretText = regexp.MustCompile(`(?i)\bbearer[ \t]+\S|(?:^|[{,?&\s])["']?` + debugSecretName + `["']?\s*[:=]`)

var errDebugSecret = errors.New("Remove credentials, cookies and tokens from the sample.")
var errDebugURL = errors.New("Use an HTTP or HTTPS sample URL without credentials.")
var errDebugHeader = errors.New("Use one Name: value header per line, up to 16 KiB.")

func debugURL(raw string) (*url.URL, uint16, error) {
	if len(raw) > debugURLLimit || strings.ContainsAny(raw, " #\\") {
		return nil, 0, errDebugURL
	}
	u, err := url.ParseRequestURI(raw)
	if err != nil || (u.Scheme != "http" && u.Scheme != "https") || u.Hostname() == "" || u.User != nil || strings.HasSuffix(u.Host, ":") {
		return nil, 0, errDebugURL
	}
	for key := range u.Query() {
		if debugSecretKey.MatchString(key) {
			return nil, 0, errDebugSecret
		}
	}
	var port uint16 = 443
	if u.Scheme == "http" {
		port = 80
	}
	if u.Port() != "" {
		p, ok := parseNonZeroPort(u.Port())
		if !ok {
			return nil, 0, errDebugURL
		}
		port = p
	}
	return u, port, nil
}

func debugHeaders(text string) (http.Header, error) {
	if len(text) > debugHeaderLimit {
		return nil, errDebugHeader
	}
	fields := make(http.Header)
	for line := range strings.SplitSeq(text, "\n") {
		line = strings.TrimSuffix(line, "\r")
		if line == "" {
			continue
		}
		key, value, ok := strings.Cut(line, ":")
		if !ok || !httpguts.ValidHeaderFieldName(key) || !httpguts.ValidHeaderFieldValue(value) {
			return nil, errDebugHeader
		}
		if debugSecretKey.MatchString(key) || debugSecretText.MatchString(value) {
			return nil, errDebugSecret
		}
		fields.Add(key, strings.TrimSpace(value))
	}
	return fields, nil
}

func (e *debugExchange) validate(previous *debugExchange) error {
	if _, _, err := debugURL(e.Request.URL); err != nil {
		return err
	}
	if err := validateDebugMethodStatus(e.Request.Method, e.Response.Status); err != nil {
		return err
	}
	if (e.Request.Body != previous.Request.Body && debugSecretText.MatchString(e.Request.Body)) ||
		(e.Response.Body != previous.Response.Body && debugSecretText.MatchString(e.Response.Body)) {
		return errDebugSecret
	}
	for _, m := range []debugMessage{e.Request, e.Response} {
		if len(m.Body) > debugBodyLimit || m.Headers == nil {
			return errors.New("Invalid or oversized module output.")
		}
		size := 0
		for k, lines := range m.Headers {
			if debugSecretKey.MatchString(k) {
				return errDebugSecret
			}
			if !httpguts.ValidHeaderFieldName(k) {
				return errDebugHeader
			}
			for _, line := range lines {
				if debugSecretText.MatchString(line) {
					return errDebugSecret
				}
				size += len(k) + len(line) + 4
				if size > debugHeaderLimit || !httpguts.ValidHeaderFieldValue(line) {
					return errDebugHeader
				}
			}
		}
	}
	return nil
}
