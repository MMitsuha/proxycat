# MITM HTTPS Rewriting

ProxyCat supports mihomo's `mitm` configuration block for HTTP and HTTPS rewrite rules. MITM is disabled by default and only runs for the active profile when both conditions are true:

- `mitm.enable` is `true`.
- The intercepted TCP destination port is listed in `mitm.ports`.

If `mitm.domain` is configured, mihomo also prefilters the connection by TLS SNI or HTTP Host before MITM handling. If `mitm.domain` is empty, matching is port-only.

UDP traffic, inner MITM upstream legs, traffic on unlisted ports, and traffic outside the configured domain filter bypass MITM.

## Editing a profile on iOS

In Profiles, swipe right on a profile and tap **MITM**. The first section shows the profile switch and the local certificate trust status. Open **Domain Filter** to paste one domain expression per line, or **Ports** to paste a comma-, space-, or newline-separated list. Tap **Reorder** and drag a rule to change its priority within its request or response phase.

Tap a rule to edit its author and description or switch it off. Save the rule, then save the MITM configuration. Disabled rules stay in the list at their original positions.

The rule editor checks URL and replacement match patterns with mihomo. Save updates the edited fields in the latest profile and validates the complete configuration. If another editor changed the same field, reopen the profile to review the latest value. Profiles that use extra rule fields, shared YAML anchors, or other syntax the form cannot safely rewrite can be edited in the profile’s YAML editor.

## Certificate Setup

HTTPS rewriting requires the device to trust ProxyCat's local MITM root CA.

On iOS:

1. Open ProxyCat Settings.
2. In `MITM Certificate`, tap `Install Certificate`.
3. iOS opens the generated `mitm_ca.crt`.
4. Install the downloaded profile in iOS Settings > General > VPN & Device Management.
5. Enable full trust in iOS Settings > General > About > Certificate Trust Settings.
6. Return to ProxyCat Settings and tap `Refresh Status`.

ProxyCat stores the generated files in the shared App Group working directory:

- `Working/mitm_ca.crt`
- `Working/mitm_ca.key`

Keep `mitm_ca.key` private. If the certificate or key is deleted, ProxyCat creates a new local root CA the next time `Install Certificate` is used, and any previously installed root CA should be removed from the device.

On macOS, `Install Certificate` opens `mitm_ca.crt` in Keychain Access. Set the certificate's trust to **Always Trust**, then return to ProxyCat and tap `Refresh Status`.

## YAML Shape

Add a `mitm` block to a profile that needs rewrite behavior:

```yaml
mitm:
  enable: true
  domain:
    - +.example.com
    - domain.com
  ports:
    - 80
    - 443
  encrypted-sni-policy: skip
  rules:
    - url: '^https?://ads\.example\.com/.*'
      action: reject
      author: Example team
      description: Block requests to the example ad server
      enabled: true

    - url: '^https?://api\.example\.com/v1/(.*)'
      action: '302'
      new: 'https://api.example.com/v2/$1'

    - url: '^https?://example\.com/.*'
      action: request-header
      old: 'User-Agent: .*'
      new: 'User-Agent: mihomo-mitm'

    - url: '^https?://example\.com/score'
      action: response-body
      old: '"score":\d+'
      new: '"score":999'
```

`domain` is optional. Its syntax matches mihomo's domain-list syntax used by settings such as `sniffer.force-domain` and `dns.fake-ip-filter`: `example.com` matches only itself, `+.example.com` matches itself and all subdomains, and DomainTrie patterns such as `*.example.com`, `.example.com`, `geosite:`, and `rule-set:` are also supported.

`encrypted-sni-policy` controls what happens when the MITM domain prefilter detects ECH / Encrypted ClientHello:

- `skip`: skip MITM and continue as a normal connection. This is the default when the field is omitted.
- `mitm`: still run MITM.
- `reject`: close the connection.

`url` is a regular expression matched against the request URL after MITM handling starts. The first enabled rule matching the URL in each phase wins. Rules default to enabled when `enabled` is omitted. Set `enabled: false` to skip a rule. The optional `author` and `description` strings appear in the rule list and editor.

## Actions

Request-side actions:

- `reject`: return `404`.
- `reject-200`: return an empty `200` HTML response.
- `reject-img`: return a 1x1 PNG.
- `reject-dict`: return `{}` with JSON content type.
- `reject-array`: return `[]` with JSON content type.
- `302`: return a `302` redirect to `new`.
- `307`: return a `307` redirect to `new`.
- `request-header`: rewrite request headers with `old` and `new`.
- `request-body`: rewrite request body with `old` and `new`.
- `request-js`: pass the request to an inline JavaScript function before forwarding.

Response-side actions:

- `response-header`: rewrite response headers with `old` and `new`.
- `response-body`: rewrite response body with `old` and `new`.
- `response-js`: pass the upstream response to an inline JavaScript function before replying.

For `302` and `307`, `new` may reference URL capture groups as `$1`, `$2`, and so on. For header and body rewrites, `old` is the regular expression to replace and `new` may also reference capture groups. Omitting `old` replaces each header line or the entire body.

Body rewrites apply to text, JSON, XML, Atom, XHTML, and form-encoded content. Requests need a known `Content-Length` and an uncompressed body. Responses can also be chunked or omit `Content-Length`. A changed gzip response is sent uncompressed with its new length.

The rewrite buffer accepts up to 1 MiB of wire data and 1 MiB of decoded text per body. Larger bodies, event streams, partial responses, and bodies with unsupported encodings pass through unchanged.

## JavaScript rules

### Write your first function

In the profile’s **MITM** editor, add a rewrite rule, enter a URL regular expression and choose **Request JavaScript** or **Response JavaScript**. Paste the function into the **JavaScript** field, save the rule, then save the MITM configuration. In YAML, use `action: request-js` or `action: response-js` and put the indented function under `script: |`. The YAML `|` preserves line breaks. The `url` field selects the message. Put any method, status or content checks inside the function.

```javascript
function rewrite(message) {
  return message
}
```

This is a working rule that forwards the message as received. To make a change, edit fields on `message` and return it. For conditional edits, return `message` early when the input does not meet your condition. The editor checks the script’s syntax. When a matching message arrives, the engine looks up `rewrite`, calls it with one argument and validates the returned object.

### What the function receives and returns

| Field | In a request | In a response |
|---|---|---|
| `url` | Absolute URL string. To change the path or query, keep the original scheme, host and port. Supply an absolute URL without credentials or a fragment. | Read-only URL of the forwarded request. |
| `method` | One of `GET`, `HEAD`, `POST`, `PUT`, `PATCH`, `DELETE` or `OPTIONS`. A rewrite must preserve whether the method is `HEAD`. | Absent. |
| `status` | Absent. | Integer from 200 to 599, excluding 206. A response to `HEAD` or one returned with status 204, 205 or 304 must have an empty body. |
| `headers` | Object with one key per header and an array of strings per key. | Same format. A repeated header has one array entry per value. |
| `body` | UTF-8 string. An absent body is `""`. | UTF-8 string. Eligible gzip responses are decoded before the call. |

Return the complete object for the current phase synchronously. Returning only `{body: "..."}`, returning a Promise (including from an `async` function), or omitting `return` discards the edits. Each call starts in a fresh JavaScript environment. Use built-ins such as `JSON.parse`, `JSON.stringify` and string methods. Globals do not carry over between requests or phases, and the environment provides neither `fetch` nor Node’s `require`.

Header keys arrive in canonical spelling, such as `Content-Type`. Set a single value with `message.headers["X-Preview"] = ["dark"]`, remove an ordinary header with `delete message.headers["X-Preview"]`, or read its first value with `(message.headers["X-Preview"] || [])[0]`. Keep repeated fields as arrays. Returning two keys that differ only in case invalidates the result. Leave transport headers such as `Host`, `Connection`, `Content-Encoding` and `Content-Length` as received. The engine updates framing when the body changes.

### Example 1 · Preview a JSON setting across both phases

Use a test host you control in place of `probe.example.test`. Its `GET /settings` endpoint should return status 200, `Content-Type: application/json` and the body `{"theme":"light","language":"zh"}`. Use the certificate setup above and merge this block into the active test profile. Replace the hostname in the domain filter, both URL patterns and the test command. In the patterns, escape each dot in the hostname with a backslash.

```yaml
mitm:
  enable: true
  domain: [probe.example.test]
  ports: [443]
  rules:
    - url: '^https://probe\.example\.test/preview/settings$'
      action: request-js
      script: |
        function rewrite(request) {
          if (request.method !== "GET") return request
          request.url = request.url.replace(/\/preview\/settings$/, "/settings")
          request.headers["X-Preview"] = ["dark"]
          return request
        }

    - url: '^https://probe\.example\.test/settings$'
      action: response-js
      script: |
        function rewrite(response) {
          if (response.status !== 200 || !response.body) return response
          const type = (response.headers["Content-Type"] || [""])[0]
          if (type.split(";")[0].trim().toLowerCase() !== "application/json") {
            return response
          }
          const settings = JSON.parse(response.body)
          if (settings && typeof settings === "object" && !Array.isArray(settings)) {
            settings.theme = "dark"
            response.body = JSON.stringify(settings)
          }
          return response
        }
```

Connect the VPN and send a GET from the test device.

```sh
curl --http1.1 -i https://probe.example.test/preview/settings
```

1. The client requests `/preview/settings`. The origin should receive `GET /settings` with `X-Preview: dark`. Check the origin’s request log for both values.
2. The response rule matches the **forwarded** URL ending in `/settings`. The client should receive status 200 and `{"theme":"dark","language":"zh"}`. A direct request to `/settings` also matches this response rule.
3. To check the guard, have the origin return a 404. The script returns that response as received. If a 200 response advertises JSON but contains malformed JSON, `JSON.parse` throws and the client receives the original response.

Each phase takes its first matching rule in profile order. Returning early, skipping an ineligible message or rejecting a script result ends processing for that phase. Put specific URL patterns before broader ones, and combine edits that need to run together in one function. The example patterns end in `$`, so a query string or trailing slash changes the match.

### Example 2 · Simulate a temporary service failure

To exercise a client’s retry handling, configure a test endpoint `GET /retry-demo` that normally returns `200`, `Content-Type: text/plain` and the body `ready`. Append this list item under the same `mitm.rules`, aligned with the other rules. The origin still receives the request.

```yaml
- url: '^https://probe\.example\.test/retry-demo$'
  action: response-js
  script: |
    function rewrite(response) {
      if (response.status !== 200 || !response.body) return response
      response.status = 503
      response.headers["Content-Type"] = ["application/json"]
      response.headers["Retry-After"] = ["5"]
      response.body = JSON.stringify({error: "maintenance"})
      return response
    }
```

```sh
curl --http1.1 -i https://probe.example.test/retry-demo
```

The client should see status `503`, `Retry-After: 5`, `Content-Type: application/json` and `{"error":"maintenance"}`. The string `"5"` in the header array is a delay in seconds. Removing the rule restores the origin’s response.

### Body eligibility and execution limits

- A message with no body can still run a script and change headers. For a message with a body, the engine checks eligibility **before** calling the function, even if the script only changes headers.
- Supported bodies include UTF-8 text, JSON, XML, Atom, XHTML and form-encoded data. A request body needs a known positive length and identity encoding (or no content encoding). A response body may have unknown length or use gzip. When the script changes gzip-decoded text, the engine sends the replacement uncompressed with its new byte length. Header-only changes preserve the encoded body.
- Wire data, decoded text and the returned body each have a 1 MiB limit. Binary bodies, event-stream responses, partial responses (206 or `Content-Range`) and unsupported encodings skip the script. A returned body change on a message with trailers is rejected.
- Each script can contain up to 64 KiB of UTF-8 source. Each call has a 250 ms execution deadline and a 16 MiB JavaScript heap. Up to three messages can reserve a slot for buffering and execution at once. A message that cannot obtain a slot within 250 ms passes through.
- An exception, timeout or invalid result discards all edits to that message, including earlier assignments in the same call. A successful request rewrite has already reached the origin by the time the response script runs.

## Viewing MITM logs

In **Logs**, search for `[MITM]` to see connection and rule events, or search for `request-js` or `response-js` to follow one phase. The same events appear in the session’s saved `mihomo-*.log`. Script diagnostics identify the host and use fixed error descriptions. To inspect values, compare the request received by your test service with the response received by your client.

| Level | Example text | What to check |
|---|---|---|
| Info | `applied changes` or `completed without changes` | The first means the engine accepted an edit. For the second, check the guard conditions and whether the returned values already matched the input. |
| Warning | `JavaScript did not initialize rewrite(message)` or `JavaScript returned an invalid message` | Check the function name and the full return object, including the header arrays. |
| Warning | `JavaScript execution failed`, `JavaScript execution timed out` or `rejected: transport header changed` | Check for exceptions (for example, malformed JSON), expensive work or edits to managed headers. |
| Debug | `skipped: unsupported body type, encoding or size` or `skipped: execution slot unavailable` | Check the body’s media type, encoding and size, or retry with fewer concurrent requests. |

If there is no script event even at Debug level, check the active profile, domain and port, the complete URL for that phase and any higher-priority rules. For ordinary rewrite actions, Info includes the matched action. TLS handshake failures appear as warnings.

## iOS Notes

For ProxyCat profiles, keep `tun.enable: true`; the Network Extension still owns the TUN file descriptor and route setup. Do not add `tun.file-descriptor` manually.

MITM only changes traffic that matches the `mitm` block. Normal routing, proxy selection, rules, and the native Proxies / Connections views continue to use the rest of the active mihomo profile.

On iOS and macOS, the VPN extension sets `dns.enhanced-mode` to `redir-host` each time it starts or reloads the active profile. This overrides `fake-ip` in the YAML whether MITM is enabled or disabled.
