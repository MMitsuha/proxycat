package libmihomo

import (
	"context"
	"errors"
	"net/http"
	"net/url"
	"strconv"
	"strings"

	C "github.com/metacubex/mihomo/constant"
	"github.com/metacubex/mihomo/rewrite"
)

type debugRule struct {
	index    int
	phase    string
	raw      rewrite.RawMitmRule
	compiled C.Rewrite
}

func debugPattern(ctx context.Context, pattern string, values ...string) (bool, error) {
	if len(pattern) > debugURLLimit {
		return false, errors.New("The test pattern exceeds 8 KiB.")
	}
	re, err := rewrite.CompileRulePattern(pattern)
	if err != nil {
		return false, errors.New("Invalid regular expression.")
	}
	for _, value := range values {
		if err := ctx.Err(); err != nil {
			return false, err
		}
		ok, err := re.MatchString(value)
		if err != nil {
			return false, errors.New("URL pattern matching timed out.")
		}
		if ok {
			return true, nil
		}
	}
	return false, nil
}

// The live handler evaluates conditions inside a private transport session.
// Evaluate their raw, compiler-validated equivalents on the sample instead.
func (rule debugRule) conditions(ctx context.Context, e *debugExchange) (bool, error) {
	req, res, raw := e.Request, e.Response, rule.raw
	if (raw.Method != "" && !strings.EqualFold(req.Method, raw.Method)) || (raw.ResponseStatus != 0 && raw.ResponseStatus != res.Status) {
		return false, nil
	}
	u, _ := url.Parse(req.URL)
	requestValues := func(key string) []string {
		if strings.EqualFold(key, "Host") {
			return []string{u.Host}
		}
		return req.Headers.Values(key)
	}
	for key, pattern := range raw.RequestHeaders {
		if ok, err := debugPattern(ctx, pattern, requestValues(key)...); !ok || err != nil {
			return ok, err
		}
	}
	for key, pattern := range raw.ResponseHeaders {
		if ok, err := debugPattern(ctx, pattern, res.Headers.Values(key)...); !ok || err != nil {
			return ok, err
		}
	}
	for _, terms := range raw.WhenAny {
		matched := true
		for _, term := range terms {
			var values []string
			switch term.Field {
			case "url":
				values = []string{req.URL}
			case "request.method":
				values = []string{req.Method}
			case "response.status":
				values = []string{strconv.Itoa(res.Status)}
			case "request.header":
				values = requestValues(term.Header)
			case "response.header":
				values = res.Headers.Values(term.Header)
			case "request-head":
				var head strings.Builder
				head.WriteString(req.Method + " " + u.RequestURI() + " HTTP/1.1\r\nHost: " + u.Host + "\r\n")
				_ = req.Headers.Write(&head)
				values = []string{head.String()}
			default:
				return false, errors.New("Unsupported offline rule condition.")
			}
			if term.Missing {
				matched = len(values) == 0
			} else {
				var err error
				matched, err = debugPattern(ctx, term.Pattern, values...)
				if err != nil {
					return false, err
				}
			}
			if !matched {
				break
			}
		}
		if matched {
			return true, nil
		}
	}
	return len(raw.WhenAny) == 0, nil
}

func (rule debugRule) apply(ctx context.Context, e *debugExchange, groups []string, logs *[]string) (bool, error) {
	m := &e.Request
	response := rule.phase == "response"
	if response {
		m = &e.Response
	}
	raw := rule.raw
	switch raw.Action {
	case C.MitmRequestHeader, C.MitmResponseHeader:
		if raw.Operation == "" {
			var headers strings.Builder
			_ = m.Headers.Write(&headers)
			h, err := debugHeaders(rule.compiled.ReplaceSubPayload(headers.String()))
			if err != nil {
				return false, err
			}
			m.Headers = h
			return false, nil
		}
		key, value := http.CanonicalHeaderKey(raw.Header), raw.New
		if raw.URLTemplate {
			value = rule.compiled.ReplaceURLPayload(groups)
			if value == "" {
				return false, errors.New("The URL template could not be expanded.")
			}
		}
		switch raw.Operation {
		case "set":
			m.Headers.Set(key, value)
		case "add":
			m.Headers.Add(key, value)
		case "replace":
			if len(m.Headers.Values(key)) > 0 {
				m.Headers.Set(key, value)
			}
		case "delete":
			m.Headers.Del(key)
		case "replace-regex":
			for i, line := range m.Headers[key] {
				m.Headers[key][i] = rule.compiled.ReplaceSubPayload(line)
			}
		}
		return false, nil
	case C.MitmRequestBody, C.MitmResponseBody, C.MitmRequestJS, C.MitmResponseJS:
		js := raw.Action == C.MitmRequestJS || raw.Action == C.MitmResponseJS
		eligible := rewrite.CanRewriteBody
		if response {
			eligible = rewrite.CanRewriteResponseBody
		}
		encoding := m.Headers.Get("Content-Encoding")
		if (m.Body != "" || !js) && (!eligible(int64(len(m.Body)), m.Headers.Get("Content-Type")) ||
			(encoding != "" && !strings.EqualFold(encoding, "identity"))) ||
			(response && (m.Status == 206 || e.Request.Method == "HEAD" && m.Body != "")) {
			return false, errors.New("Use an uncompressed text or JSON body with a matching Content-Type.")
		}
		body := m.Body
		if js {
			local, err := rule.script(ctx, e, logs)
			if err != nil || local {
				return local, err
			}
		} else {
			m.Body = rule.compiled.ReplaceSubPayload(body)
		}
		if body != m.Body {
			m.Headers.Del("Content-Encoding")
			m.Headers.Set("Content-Length", strconv.Itoa(len(m.Body)))
		}
		return false, nil
	case C.MitmTransparent:
		from, _, _ := debugURL(e.Request.URL)
		target, _, err := debugURL(rule.compiled.ReplaceURLPayload(groups))
		if err != nil || !strings.EqualFold(from.Host, target.Host) || from.Scheme != target.Scheme {
			return false, errors.New("Cross-origin transparent rewrites are unavailable offline.")
		}
		e.Request.URL = target.String()
		return false, nil
	}

	// A synthetic reply ends the exchange before any response-phase rules.
	res := debugMessage{Status: 200, Headers: make(http.Header)}
	switch raw.Action {
	case C.Mitm302, C.Mitm307:
		location := rule.compiled.ReplaceURLPayload(groups)
		if location == "" {
			return false, errors.New("The URL template could not be expanded.")
		}
		res.Status, _ = strconv.Atoi(raw.Action.String())
		res.Headers.Set("Location", location)
	case C.MitmLocalResponse:
		if raw.BodyBase64 != "" {
			return false, errors.New("Binary actions are unavailable in text previews.")
		}
		if raw.Status != 0 {
			res.Status = raw.Status
		}
		res.Body = raw.New
		for key, value := range raw.Headers {
			res.Headers.Set(key, value)
		}
	case C.MitmRejectDict, C.MitmRejectArray:
		res.Body = "{}"
		if raw.Action == C.MitmRejectArray {
			res.Body = "[]"
		}
		res.Headers.Set("Content-Type", "application/json; charset=utf-8")
	case C.MitmReject, C.MitmRejectNoDrop, C.MitmReject200:
		if raw.Action != C.MitmReject200 {
			res.Status = 404
		}
		res.Headers.Set("Content-Type", "text/html; charset=utf-8")
	case C.MitmRequestJSBinary, C.MitmResponseJSBinary, C.MitmRejectImg, C.MitmRejectTinyGIF:
		return false, errors.New("Binary actions are unavailable in text previews.")
	case C.MitmRequestJSON, C.MitmResponseJSON:
		return false, errors.New("This rule matches, but jq execution is unavailable offline.")
	case C.MitmRejectDrop:
		return false, errors.New("This rule drops the request. There is no response to preview.")
	default:
		return false, errors.New("This action is unavailable offline.")
	}
	e.Response = res
	e.finishReply()
	return true, nil
}

func (e *debugExchange) finishReply() {
	res := &e.Response
	if res.Body != "" && res.Headers.Get("Content-Type") == "" {
		res.Headers.Set("Content-Type", http.DetectContentType([]byte(res.Body)))
	}
	if res.Status != 204 && res.Status != 304 {
		res.Headers.Set("Content-Length", strconv.Itoa(len(res.Body)))
	}
}
