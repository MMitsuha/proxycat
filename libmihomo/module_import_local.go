package libmihomo

import (
	"bufio"
	"bytes"
	"encoding/base64"
	"fmt"
	"io"
	"mime"
	"net/http"
	"net/url"
	"path"
	"slices"
	"strconv"
	"strings"
	"unicode/utf8"
)

const maxModuleFileSize = 1 << 20

// Discovery and offline compilation resolve the same cache keys. The tunnel
// never follows these URLs, and a missing file is not an empty local reply.
func (m *moduleImporter) cachedModuleFile(raw string) ([]byte, bool) {
	ref, err := url.Parse(raw)
	if err != nil || raw == "" || len(raw) > 4096 || strings.ContainsAny(raw, " \r\n\t") {
		m.warn("invalid module resource URL")
		return nil, false
	}
	if base, err := url.Parse(m.input.URL); err == nil && !ref.IsAbs() && base.IsAbs() {
		ref = base.ResolveReference(ref)
	}
	if ref.Scheme != "https" || ref.Hostname() == "" || ref.User != nil {
		m.warn("module resources require HTTPS without credentials")
		return nil, false
	}
	ref.Fragment = ""
	address := ref.String()
	if !slices.Contains(m.out.FileURLs, address) {
		if len(m.out.FileURLs) >= 64 {
			m.err = fmt.Errorf("module exceeds 64 file resources")
			return nil, false
		}
		m.out.FileURLs = append(m.out.FileURLs, address)
	}
	data, found := m.input.Files[address]
	if !found {
		return nil, false
	}
	if len(data) > maxModuleFileSize {
		m.err = fmt.Errorf("line %d: module file exceeds 1 MiB", m.line)
		return nil, false
	}
	m.size += len(data)
	if m.size > 4<<20 {
		m.err = fmt.Errorf("expanded module is too large")
		return nil, false
	}
	return data, true
}

func (m *moduleImporter) cachedRewriteFile(raw, pattern string) ([]byte, bool) {
	data, ready := m.cachedModuleFile(raw)
	if !ready {
		m.pendingRules = true
		m.pendingHTTP = append(m.pendingHTTP, pattern)
	}
	return data, ready
}

func (m *moduleImporter) simpleResponse(pattern, text string) {
	raw, err := base64.StdEncoding.DecodeString(text)
	if err != nil {
		m.warn("invalid encoded HTTP response")
		return
	}
	res, err := http.ReadResponse(bufio.NewReader(bytes.NewReader(raw)), nil)
	if err != nil {
		m.warn("invalid HTTP response")
		return
	}
	defer res.Body.Close()
	body, err := io.ReadAll(io.LimitReader(res.Body, maxModuleFileSize+1))
	if err != nil || res.Header.Get("Content-Encoding") != "" {
		m.warn("unsupported encoded HTTP response")
		return
	}
	headers := map[string]string{}
	for name, values := range res.Header {
		if name == "Content-Length" || name == "Connection" || name == "Transfer-Encoding" {
			continue
		}
		if len(values) != 1 {
			m.warn("unsupported repeated response header")
			return
		}
		headers[name] = values[0]
	}
	m.localAnswer(pattern, body, strconv.Itoa(res.StatusCode), headers)
}

func (m *moduleImporter) echoResponse(pattern string, args []string) {
	if len(args) < 3 || !strings.EqualFold(args[len(args)-2], "echo-response") {
		m.warn("invalid echo-response declaration")
		return
	}
	head := strings.Join(args[:len(args)-2], " ")
	parts := strings.Split(head, "\\r\\n")
	headers := map[string]string{"Content-Type": strings.TrimSpace(parts[0])}
	if !moduleHeaders(parts[1:], headers) {
		m.warn("invalid echo-response headers")
		return
	}
	data, ready := m.cachedRewriteFile(args[len(args)-1], pattern)
	if ready {
		m.localAnswer(pattern, data, "200", headers)
	}
}

func moduleHeaders(parts []string, headers map[string]string) bool {
	for _, pair := range parts {
		if strings.TrimSpace(pair) == "" {
			continue
		}
		name, value, ok := strings.Cut(pair, ":")
		name = http.CanonicalHeaderKey(strings.TrimSpace(name))
		if !ok || name == "" {
			return false
		}
		if _, exists := headers[name]; exists {
			return false
		}
		headers[name] = strings.TrimSpace(value)
	}
	return true
}

func (m *moduleImporter) mapLocal(line string) {
	pattern, rest, ok := strings.Cut(strings.ReplaceAll(line, "\t", " "), " ")
	if !ok {
		m.warn("missing local response")
		return
	}
	opts := moduleOptions(rest)
	headers := map[string]string{}
	raw := opts["header"]
	if raw != "" && !strings.Contains(raw, ":") {
		text, err := base64.StdEncoding.DecodeString(raw)
		if err != nil || !utf8.Valid(text) {
			m.warn("invalid local response headers")
			return
		}
		raw = strings.ReplaceAll(string(text), "\n", "|")
	}
	if !moduleHeaders(strings.Split(raw, "|"), headers) {
		m.warn("invalid local response headers")
		return
	}
	kind := strings.ToLower(opts["data-type"])
	source := opts["data-path"]
	body := []byte(opts["data"])
	contentType := ""
	switch kind {
	case "text", "text/plain":
		contentType = "text/plain"
	case "json", "application/json":
		contentType = "application/json"
	case "html", "xml", "css", "js", "jpg", "jpeg", "gif", "png", "webp", "svg", "mp4":
		contentType = mime.TypeByExtension("." + kind)
	case "tiny-gif":
		body, _ = base64.StdEncoding.DecodeString("R0lGODlhAQABAIAAAAAAAP///yH5BAEAAAAALAAAAAABAAEAAAIBRAA7")
		contentType = "image/gif"
	case "base64":
		contentType = "application/octet-stream"
	case "", "file":
		if source == "" {
			source = opts["data"]
		}
		if source == "" {
			m.warn("missing local response file")
			return
		}
		if parsed, err := url.Parse(source); err == nil {
			contentType = mime.TypeByExtension(path.Ext(parsed.Path))
		}
	default:
		m.warn("unsupported local response type")
		return
	}
	if source != "" {
		var ready bool
		body, ready = m.cachedRewriteFile(source, pattern)
		if !ready {
			return
		}
	}
	if kind == "base64" || strings.EqualFold(opts["mock-data-is-base64"], "true") || opts["mock-data-is-base64"] == "1" {
		data, err := base64.StdEncoding.DecodeString(string(body))
		if err != nil {
			m.warn("invalid Base64 response")
			return
		}
		body = data
	}
	if headers["Content-Type"] == "" && contentType != "" {
		headers["Content-Type"] = contentType
	}
	m.localAnswer(pattern, body, opts["status-code"], headers)
}

func (m *moduleImporter) localAnswer(pattern string, body []byte, code string, headers map[string]string) {
	status := 200
	if code != "" {
		status, _ = strconv.Atoi(code)
	}
	if pattern == "" || status < 200 || status > 599 {
		m.warn("invalid local response")
		return
	}
	if len(body) > maxModuleFileSize {
		m.err = fmt.Errorf("line %d: local response exceeds 1 MiB", m.line)
		return
	}
	rule := map[string]any{"action": "local-response", "url": pattern, "status": status}
	if utf8.Valid(body) {
		rule["new"] = string(body)
	} else {
		rule["body-base64"] = base64.StdEncoding.EncodeToString(body)
	}
	if len(headers) > 0 {
		rule["headers"] = headers
	}
	m.tls.Rules = append(m.tls.Rules, rule)
}
