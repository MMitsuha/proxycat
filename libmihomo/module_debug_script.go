package libmihomo

import (
	"context"
	"encoding/json"
	"errors"
	"net/http"
	"reflect"
	"strings"
	"time"

	quickjs "github.com/go-quickjs/go-quickjs"
)

// Do not call the live script runtime, even with an empty allowlist. It binds
// shared storage, notifications and policy callbacks during initialization.
// This VM gets only sample text, a bounded log sink and a refusal callback.
func (rule debugRule) script(parent context.Context, e *debugExchange, logs *[]string) (bool, error) {
	source := rule.raw.Script
	var options struct {
		Argument string `json:"argument"`
		Family   string `json:"family"`
		Object   bool   `json:"object"`
	}
	if rest, ok := strings.CutPrefix(source, "// @proxycat-module "); ok {
		var line string
		line, source, _ = strings.Cut(rest, "\n")
		if json.Unmarshal([]byte(line), &options) != nil || options.Family == "" {
			return false, errors.New("Invalid module script metadata.")
		}
		if rule.raw.ScriptArgument != nil {
			options.Argument = *rule.raw.ScriptArgument
		}
	}
	if len(source) > 256<<10 {
		return false, errors.New("Offline scripts are limited to 256 KiB.")
	}
	request := rule.phase == "request"
	message := e.Request
	var original *debugMessage
	if !request {
		message = e.Response
		message.URL = e.Request.URL
		original = &debugMessage{URL: e.Request.URL, Method: e.Request.Method, Headers: e.Request.Headers}
	}
	input, err := json.Marshal(map[string]any{"message": message, "original": original, "options": options})
	if err != nil {
		return false, err
	}
	ctx, cancel := context.WithTimeout(parent, 250*time.Millisecond)
	defer cancel()
	vm := quickjs.New(quickjs.WithMemoryLimit(16<<20), quickjs.WithMaxCallDepth(256), quickjs.WithoutCodeGeneration())
	defer vm.Close()
	blocked := false
	logLine := func(line string) {
		if len(*logs) < 32 && len(line) <= 2048 && !debugSecretText.MatchString(line) {
			*logs = append(*logs, line)
		}
	}
	setup, err := vm.EvalContext(ctx, debugScriptBridge)
	if err != nil {
		return false, errors.New("Could not start the offline script environment.")
	}
	run, err := setup.CallContext(ctx, string(input), logLine, func() { blocked = true })
	var fn, out quickjs.Value
	if err == nil {
		fn, err = vm.EvalContext(ctx, source+"\n;typeof rewrite === 'function' ? rewrite : undefined")
	}
	if err == nil && fn.Kind() == quickjs.KindFunction {
		out, err = run.CallContext(ctx, fn)
		if err == nil {
			out, err = out.Await(ctx)
		}
	}
	if blocked {
		return false, errors.New("The script tried to use an operation disabled offline.")
	}
	if ctx.Err() != nil || errors.Is(err, context.DeadlineExceeded) {
		return false, errors.New("The script exceeded the 250 ms time limit.")
	}
	if err != nil || !out.IsString() {
		return false, errors.New("Script failed. Check its entry point, result and offline API support.")
	}
	var result struct {
		debugMessage
		LocalReply bool `json:"localReply"`
	}
	output := out.String()
	invalid := errors.New("The script returned an invalid HTTP message.")
	if len(output) > 2*debugBodyLimit || json.Unmarshal([]byte(output), &result) != nil || result.Headers == nil {
		return false, invalid
	}
	headers := make(http.Header)
	for name, values := range result.Headers {
		key := http.CanonicalHeaderKey(name)
		if _, duplicate := headers[key]; duplicate || values == nil {
			return false, invalid
		}
		headers[key] = values
	}
	result.Headers = headers
	for _, key := range []string{"Host", "Content-Length", "Content-Encoding", "Content-Range", "Transfer-Encoding", "Connection", "Proxy-Connection", "Keep-Alive", "Te", "Trailer", "Upgrade", "Proxy-Authenticate", "Expect"} {
		var expected []string
		if !result.LocalReply {
			expected = message.Headers[key]
		}
		if !reflect.DeepEqual(headers[key], expected) {
			return false, invalid
		}
	}
	if request && !result.LocalReply {
		from, _, _ := debugURL(e.Request.URL)
		to, _, err := debugURL(result.URL)
		if err != nil || from.Scheme != to.Scheme || !strings.EqualFold(from.Host, to.Host) || result.Status != 0 ||
			(message.Method == "HEAD") != (result.Method == "HEAD") {
			return false, invalid
		}
		e.Request = result.debugMessage
		return false, nil
	}
	if result.LocalReply != request || result.Method != "" ||
		(!request && (result.URL != message.URL || result.Status == 206)) ||
		(result.Body != "" && (result.Status == 204 || result.Status == 205 || result.Status == 304 || e.Request.Method == "HEAD")) {
		return false, invalid
	}
	e.Response = result.debugMessage
	e.Response.URL = ""
	if result.LocalReply {
		e.finishReply()
	}
	return result.LocalReply, nil
}

// All user code, including property access and serialization, runs under
// the same deadline. No JS object or exception is inspected by the host.
const debugScriptBridge = `(input, log, denied) => {
	const {message, original, options} = JSON.parse(input)
	const stringify = JSON.stringify
	const isRequest = !original
	const block = () => { denied(); throw Error("offline") }
	const print = (...args) => log(args.map(v => typeof v === "string" ? v : stringify(v)).join(" ").slice(0, 512))
	globalThis.console = {log: print, debug: print, info: print, warn: print, error: print}
	globalThis.fetch = globalThis.notify = globalThis.setTimeout = globalThis.setInterval = block
	globalThis.storage = {getItem:block, setItem:block, removeItem:block, clear:block}
	function headers(input, source = {}) {
		const fields = Object.create(null)
		for (const [name, value] of Object.entries(input)) {
			const previous = Object.hasOwn(source, name) && source[name]
			fields[name] = previous && previous.join(", ") === value ? previous : Array.isArray(value) ? value : [value]
		}
		return fields
	}
	function reply({status=200, headers: fields={}, body=""} = {}) {
		return {localReply:true, status, headers:headers(fields), body}
	}
	globalThis.proxycat = Object.freeze({respond:reply, http:block, selected:block, select:block, mode:block, network:block})
	function flat(m) {
		const out = {...m, headers:Object.fromEntries(Object.entries(m.headers).map(([k,v]) => [k,v.join(", ")]))}
		if (m.status) out.statusCode = m.status
		return out
	}
	function patch(result) {
		if (result == null) return message
		if (typeof result !== "object") throw Error()
		const local = isRequest && ("response" in result || "status" in result || "statusCode" in result)
		const changes = local && "response" in result ? result.response : result
		if ("bodyBytes" in changes) throw Error()
		const out = local ? reply() : message
		if ("headers" in changes) out.headers = headers(changes.headers, out.headers)
		if ("body" in changes) out.body = changes.body
		if (isRequest && !local) {
			if ("method" in changes) out.method = changes.method
			if ("url" in changes) out.url = changes.url
		} else if ("status" in changes || "statusCode" in changes) {
			const value = String(changes.status ?? changes.statusCode)
			const match = /^(?:HTTP\/[\d.]+\s+)?(\d{3})(?:\s|$)/i.exec(value)
			if (!match) throw Error()
			out.status = Number(match[1])
		}
		return out
	}
	const compat = !!options.family
	if (compat) {
		globalThis.$argument = options.object ? JSON.parse(options.argument) : options.argument
		globalThis.$request = flat(original ?? message)
		if (original) globalThis.$response = flat(message)
		globalThis.$environment = {app:"ProxyCat", params:{}}
		if (options.family === "qx" || options.family === "quantumultx") {
			globalThis.$prefs = {valueForKey:block, setValueForKey:block, removeValueForKey:block}
			globalThis.$task = {fetch:block}
			globalThis.$notify = block
		} else {
			globalThis.$persistentStore = {read:block, write:block}
			globalThis.$notification = {post:block}
			globalThis.$httpClient = {get:block, post:block, head:block, put:block, delete:block, patch:block, options:block}
		}
	}
	return async fn => {
		const result = await new Promise(resolve => {
			let completed = false
			function done(value) {
				if (completed) throw Error()
				completed = true
				const out = compat ? patch(value) : value
				Promise.resolve().then(() => resolve(out))
			}
			if (compat) { globalThis.$done = done; fn() }
			else {
				const value = fn(message, done)
				if (value !== undefined) done(value)
			}
		})
		if (typeof result?.body !== "string" || "bodyBytes" in result) throw Error()
		return stringify(result)
	}
}`
