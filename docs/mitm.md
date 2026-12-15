# MITM HTTPS Rewriting

ProxyCat supports mihomo's `mitm` configuration block for HTTP and HTTPS rewrite rules. Profile MITM is disabled by default. A profile's own rules apply when both conditions are true:

- `mitm.enable` is `true`.
- The intercepted TCP destination port is listed in `mitm.ports`.

If `mitm.domain` is configured, mihomo also prefilters the connection by TLS SNI or HTTP Host before MITM handling. If `mitm.domain` is empty, matching is port-only.

Inner MITM upstream legs, traffic on unlisted ports and traffic outside a scope's domain filter bypass that scope. UDP is never decrypted. With `auto-quic-fallback: true`, the core rejects UDP 443 for known hosts matching an enabled positive MITM scope on port 443, so clients can retry over TCP. Unknown hosts and names matching `exclude-domain` are not targeted by that scope. Legacy profiles default to no QUIC fallback.

## Independent modules

Open **Profiles → Modules** and add a file, text or HTTPS URL. New modules start disabled. An enabled module applies across profiles without changing the subscription. At startup and reload the tunnel reads the saved module sources, parameters and scripts locally. The first matching rule in each phase wins, starting with the highest module in the list and ending with the enabled profile's rules. Domain, exclusion and port checks stay separate for every scope. Turning on a module does not turn on a disabled profile's rules or jobs.

Try the [demo module](examples/mitm-module.yaml). With the CA trusted, the module enabled and VPN connected, opening `https://example.com/proxycat` returns `Hello (green)` locally. Change the greeting or color in **Module Parameters**, save, then try the same address again. The script job is available under **Modules → Script Jobs**. The JSON and transparent examples require a matching upstream endpoint to have a visible effect.

Native modules keep the profile's `mitm` structure. Top-level `name`, `description` and `parameters` are optional. Parameters use `key`, `title`, `default`, `kind` (text, toggle or choice) and `choices` for a picker. Quote placeholders like `'{{color}}'`. Expansion is in scalar values, not YAML keys. Parameters are literal substitutions, not JavaScript or regular-expression escaping. Use only trusted modules and values.

- HTTPS rules require an explicit domain list; the default port is 443. For imported, exclusively plain HTTP rules without a host declaration, the importer can infer a host and port only from an anchored literal HTTP URL pattern. This scope never handles TLS or QUIC. Jobs alone need no domains. The module switch takes precedence over its YAML enable flag. Modules skip encrypted SNI and use the QUIC preference in their parameters (on by default).
- **Allowed Network Hosts** in the module controls script networking, including for native modules; an empty list grants no network access. A remote module cannot grant this permission to itself. The profile's own scripts retain their original `network-hosts` behavior.
- The importer recognizes common Surge, Loon, Quantumult X and Stash rewrite, parameter and script syntax. Review warnings and code before enabling. Map Local and echo-response support cached HTTPS resources and binary bodies. A reject rule combining `URL-REGEX` and `USER-AGENT` checks both on the same HTTP request, within the module's host list.
- In imported host lists, `api.example.org:*` covers all nonzero ports, including nonstandard HTTPS ports. It requires an identifiable HTTP host or TLS SNI. `-api.example.org:8443` excludes just that port; `-api.example.org:*` excludes all ports. HTTP and HTTPS domains remain separate. A module containing only all-port exclusions needs routing permission to exempt those hosts from other MITM rules and automatic QUIC fallback. It cannot enable decryption.
- **Allow Routing, Host Changes and Proxy Selection** is off by default. Opting in permits bounded domain and IP rules, static hosts, supported HTTPS rule sets, listing groups and selecting proxies. Existing profile Hosts take precedence. DIRECT, REJECT and REJECT-DROP are supported. PROXY and custom exits explicitly chosen in the parameter editor require an exact proxy or group name in the active profile. If absent, the rule is skipped, not mapped to DIRECT.
- Logical rules support nested `AND`, `OR` and `NOT` with validated domains, domain wildcards, keywords and CIDRs. Port, network and protocol tests can narrow the scope. `PROTOCOL,QUIC` checks for a QUIC Initial or a successful QUIC sniff, not just UDP port 443. Unsupported conditions invalidate the whole rule. Catch-all rules, DNS settings and proxy definitions are not imported. `pre-matching` puts a rule ahead of ordinary module rules; `no-resolve` is retained on CIDRs. `no-track` does not disable ProxyCat connection logging.
- **Allow Network Status and Mode Changes** is a second, independent consent under routing permission. It is off even for existing modules with proxy selection rights. It allows `proxycat.network()`, `proxycat.mode()` and `proxycat.setMode("rule" | "direct" | "global")`, plus compatible Surge, Loon and Quantumult X configuration methods. Network status reports interface class, not SSID or network addresses. A switch to global mode requires a valid selected exit.
- Download or refresh explicitly, then save. Optional automatic refresh runs when foregrounded after 24 hours, only for enabled modules without routing permission. New resource URLs or changes to the scope key require manual review. Failures retain the previous snapshot. Limits: 2 MiB of source, 64 scripts of 2 MiB each, 64 resource files of 1 MiB each, 8 MiB for the entire catalog including disabled entries. Imported scripts and argument expansion share a 4 MiB budget per module. Identical cached script bytes are stored once even across modules. Rules and jobs reuse compiled code for the same entry point but retain independent arguments and the permissions and storage of their own module.

### Panels, events and nodes

Open [the panel example](examples/module-panel.yaml) as a local module. Static panels are available offline. Script panels run through the connected tunnel, manually or at the configured interval while visible (minimum 60 seconds). Native jobs return JSON text; compatible third-party jobs can call `$done({title, content, icon})`. A Surge `[Panel]` entry binds to a generic script by `script-name`. The script sees `$trigger` as `button` or `auto-interval`. Other generic jobs can run from the proxy node menu with the selected name in `$environment.params.node`.

Module job kinds include manual, cron, panel, generic, network-changed and event. Supported event names include `network-changed`, `engine-started`, `profile-reloaded`, `notification` and `wake`. Network events use actual path changes or recovery, not every path monitor callback. A module cannot register arbitrary OS events.

Common third-party interfaces include `$request`, `$response`, `$done`, `$argument`, `$persistentStore`, `$prefs`, `$httpClient`, `$task.fetch`, `$notification.post` and `$notify`. Scripts in the same installed module share storage; separate modules and standalone profile scripts remain isolated. Authorized scripts can use `proxycat.groups()`, `proxycat.selected(group)`, `proxycat.select(group, name)` and supported family-specific selectors. HTTP requests with an explicit policy must pass both the host and proxy permission checks. A denied named proxy never falls back to direct.

### Browser and module compatibility

- HTML is parsed as an inert document using `new DOMParser().parseFromString(source, "text/html")`. CSS selectors, attributes, class lists, datasets, inline style, fragment edits, tree traversal and serialization are available. The parser does not execute page scripts, request linked resources or render layout. HTML input is limited to 256 KiB, depth 64 and 8192 parsing events.
- Modules can use `fetch`, `Headers`, `Request`, `Response`, `Blob`, `FormData`, abort signals, timers, text codecs and binary bodies. Cookies are isolated per invocation. Loon DNS queries honor the exact same host permissions and request count as HTTP; only A/AAAA queries via the configured resolver are supported.
- The importer understands Loon conditional rules and scripts, typed arguments, single-URL capture references, QX `url-and-header` and JSON path operations, plus ordered Surge/Stash body replacements. QX matches a reconstructed request head, not the exact original wire bytes. Unsupported conditional structures are skipped rather than applied without their conditions.

### Rich notifications

Import [the Reading List example](examples/module-notification.yaml), enable it and connect the tunnel. Allow notifications in **Script Jobs**. Run **Reading List: Preview**. Tap the notification, then refresh the module panel. Its content should change from `None` to `News, Books`. No outbound access is needed to run the demo.

`notify(title, body, options)`, `$notification.post(title, subtitle, body, options)` and `$notify` support `open-url`, `clipboard`, `sound`, `media-url` and `media-base64`. PNG, JPEG and GIF attachments are supported. The entire options object is limited to 400 KiB; HTTPS images must be on a permitted host and fit in 1 MiB. Invalid images fall back to text. Opening a link or writing the clipboard requires an explicit action in the app.

Declare a job with `kind: event` and `event: notification` or use Surge `type=event,event-name=notification`. A tap sends the originating module a one-use event through the active tunnel. Read the original notification via `JSON.parse(event.input).notification` in native jobs, or `$event.notification` in compatible scripts. The image bytes are omitted. Only the latest 64 receipts are retained for up to 24 hours; stopping the tunnel clears them.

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
- `reject-tinygif`, `reject-no-drop`, `reject-drop`: tiny GIF, explicit rejection, or termination without an HTTP reply.
- `302`: return a `302` redirect to `new`.
- `307`: return a `307` redirect to `new`.
- `local-response`: reply directly with the text in `new`, optional `status` (default 200) and optional `headers` mapping. A request script can instead return `proxycat.respond({status: 200, headers: {"Content-Type": "text/plain"}, body: "ok"})` without forwarding the request.
- `transparent`: send to a fixed HTTP(S) destination in `new` without a redirect. Path and query can use capture references. No HTTPS downgrade. Cross-origin changes are restricted to bodyless GET/HEAD and do not forward credentials.
- `request-json`: transform a JSON request using a restricted jq expression in `new`, for example `del(.debug)`.
- `request-header`: rewrite request headers with `old` and `new`.
- `request-body`: rewrite request body with `old` and `new`.
- `request-js`: pass a text request to an inline JavaScript function before forwarding.
- `request-js-binary`: run the function on a protobuf or octet-stream upload.

Response-side actions:

- `response-header`: rewrite response headers with `old` and `new`.
- `response-body`: rewrite response body with `old` and `new`.
- `response-json`: transform JSON using a restricted jq expression such as `del(.debug) | .preview = true`. The expression must yield one result. This is not an unrestricted jq runtime.
- `response-js`: pass the upstream response with a text body to an inline JavaScript function before replying.
- `response-js-binary`: pass a protobuf or octet-stream response to an inline function with a `Uint8Array` body.

For `302` and `307`, `new` may reference URL capture groups as `$1`, `$2`, and so on. For header and body rewrites, `old` is the regular expression to replace and `new` may also reference capture groups. Omitting `old` replaces each header line or the entire body.

Rules can add `method`, `response-status`, `request-headers` and `response-headers` conditions (header values are regular expressions). Header actions can specify `header` and `operation` (add, delete, replace, replace-regex, set). Only header rules can opt into `continue: true` to apply additional matching rules. Legacy actions still stop on their first match.

JSON actions support gojq expressions including functions, variables, interpolation, destructuring, `reduce`, `foreach`, `try/catch`, regex, grouping, dynamic paths and consumed generators. The program must produce one JSON document. The 8 KiB expression, 250 ms runtime, instruction, intermediate expansion and 1 MiB output budgets protect the tunnel. Failure or multiple results preserve the original body. System I/O, module loading, environment access and unbounded execution are not supported.

Body rewrites apply to text, JSON, XML, Atom, XHTML, and form-encoded content. Requests need a known `Content-Length`. Responses can also be chunked or omit `Content-Length`. Supported single encodings include gzip, x-gzip, Brotli and deflate (raw or zlib). Changed bodies are sent uncompressed with their new length. Stacked or unsupported encodings pass through.

The rewrite buffer accepts up to 1 MiB of wire data and 1 MiB of decoded data per body. Larger bodies, event streams, partial responses, and bodies with unsupported encodings pass through unchanged.

## JavaScript rules

The Chinese example guide includes four rewrite rules, five script jobs, and a local HTTP origin. Each example gives the input and the expected result. [中文逐项示例](examples/javascript.md) · [Rewrite YAML](examples/js-rewrite.yaml) · [Jobs YAML](examples/js-jobs.yaml)

### Write your first function

In the profile’s **MITM** editor, add a rewrite rule, enter a URL regular expression and choose the request or response JavaScript action for the payload’s media type. Paste the function into the **JavaScript** field, save the rule, then save the MITM configuration. In YAML, use `request-js`, `request-js-binary`, `response-js` or `response-js-binary` as the `action` and put the indented function under `script: |`. The YAML `|` preserves line breaks. The `url` field selects the message. Put any method, status or content checks inside the function.

```javascript
function rewrite(message) {
  return message
}
```

This is a working rule that forwards the message as received. To make a change, edit fields on `message` and return it. For conditional edits, return `message` early when the input does not meet your condition. The editor checks the script’s syntax. When a matching message arrives, the engine looks up `rewrite`, passes the message and a completion callback, then validates the result.

### What the function receives and returns

| Field | In a request | In a response |
|---|---|---|
| `url` | Absolute URL string. To change the path or query, keep the original scheme, host and port. Supply an absolute URL without credentials or a fragment. | Read-only URL of the forwarded request. |
| `method` | One of `GET`, `HEAD`, `POST`, `PUT`, `PATCH`, `DELETE` or `OPTIONS`. A rewrite must preserve whether the method is `HEAD`. | Absent. |
| `status` | Absent. | Integer from 200 to 599, excluding 206. A response to `HEAD` or one returned with status 204, 205 or 304 must have an empty body. |
| `headers` | Object with one key per header and an array of strings per key. | Same format. A repeated header has one array entry per value. |
| `body` | UTF-8 text view of the input, or `""` for an empty body. Invalid UTF-8 is displayed with replacement characters. | Same text view, after any supported decompression. |
| `bodyBytes` | Exact decoded bytes as a `Uint8Array`. Edit in place or assign a new array or subarray. | Same byte view, including on text rules. |
| `request` | Absent. | Snapshot of the forwarded request’s `url`, `method` and `headers`. For example, `response.request.headers["User-Agent"]?.[0]` reads the client identifier. |

Return the complete message or pass it to `done(message)` once. For asynchronous work, call `done` from a callback or promise continuation instead of returning a promise. Both body fields start from the same input. Change one view, or make both edits represent exactly the same bytes. Conflicting edits discard the entire rewrite. Each call starts in a fresh JavaScript environment. Globals do not carry over between requests or phases. Network-enabled profile scripts and modules have `fetch`; Node’s `require` is unavailable.

Header keys arrive in canonical spelling, such as `Content-Type`. Set a single value with `message.headers["X-Preview"] = ["dark"]`, remove an ordinary header with `delete message.headers["X-Preview"]`, or read its first value with `(message.headers["X-Preview"] || [])[0]`. Keep repeated fields as arrays. Returning two keys that differ only in case invalidates the result. Leave transport headers such as `Host`, `Connection`, `Content-Encoding` and `Content-Length` as received. The engine updates framing when the body changes.

### Store data between calls

A script can persist strings with `storage.setItem(key, value)`, read them with `storage.getItem(key)` (which returns `null` for a missing key), and delete them with `storage.removeItem(key)`. Identical script source shares a storage namespace in the local mihomo cache. Scripts with identical source can retrieve the same values after a reload or restart. Editing the source selects a different namespace. Each key is 1 to 256 UTF-8 bytes. A namespace allows up to 64 keys and 256 KiB of key and value data combined. A script invocation allows 16 write or delete operations. Storage writes take effect immediately, including when the returned HTTP message later fails validation.

### Call an HTTP endpoint

List the exact destination hostnames or IP addresses in the rule’s `network-hosts` field, or enter them under **Allowed Network Hosts**. Use `proxycat.http(options, callback)` inside `rewrite` or `run`. The callback receives `(null, response)` on an HTTP response, including a non-2xx status, or `(errorString, null)` on failure. The response contains `status`, `headers` (arrays of strings) and text `body`. Supply request headers and a string body explicitly when needed. Connections use the core’s direct outbound dialer. Redirects are checked against the same host list.

Calls run in queue order after the entry function returns. Complete the invocation from the callback and return from the entry function without a value. Calling `done` or returning a result completes the invocation and skips remaining queued work. One invocation may send up to eight requests, each with a maximum 1 MiB text payload in either direction.

### Run a manual or scheduled task

Add `jobs` to the profile’s existing `mitm` mapping. The example checks the status of an endpoint you control. Replace the two instances of `status.example.test` with its hostname, reload the profile and connect the VPN with MITM enabled.

```yaml
mitm:
  enable: true
  jobs:
    - name: Endpoint status
      cron: "0 9 * * *"
      network-hosts: [status.example.test]
      script: |
        function run(event, done) {
          proxycat.http({url: "https://status.example.test/health"}, (error, reply) => {
            const status = error || ("HTTP " + reply.status)
            const label = event.input || "Endpoint status"
            notify(label, status)
            done(status)
          })
        }
```

In **Settings → Script Jobs**, select the task, optionally enter a label, and run it to see its result. Enable system notifications on the same screen to receive alerts. The five cron fields represent minute, hour, day of month, month and day of week in device local time. Six fields add leading seconds; seven also add a year. The scheduler accepts `TZ=` or `CRON_TZ=`, aliases such as `@daily` and `@every 30m`, and calendar expressions such as `L`, `LW`, `15W` and `MON#2`. For example, `CRON_TZ=Asia/Shanghai 0 9 * * MON-FRI` runs on weekdays at 09:00 Shanghai time. Minimum interval: ten seconds. Omit `cron` for manual jobs. Schedules run while the tunnel is active. A new connection starts from the next scheduled time. Set `enabled: false` to disable the job.

`run(event, done)` receives `event.trigger` (`"manual"` or `"cron"`) and `event.input` (a string, empty for scheduled runs). Return text directly or call `done(text)`. Input and output are each limited to 64 KiB. A job name identifies one task in the current profile. The same task runs at most once concurrently.

Both rewrites and jobs can call `notify(title, body)`. A true return value means the platform accepted the submission for scheduling. Delivery depends on system notification settings. The title accepts 1–256 UTF-8 bytes and the body up to 4096 bytes, with at most four accepted submissions per invocation. Notifications and completed HTTP calls take effect even if the script later fails.

### Rewrite a protobuf response

For a protobuf response, put your decoder and encoder in the same script as `rewrite`. Use `response.bodyBytes` as the decoder input and assign the encoded result back to that field. The following example edits a test message whose schema defines field 1 as a boolean. The input bytes `08 01` encode `true`.

```yaml
- url: '^https://probe\.example\.test/flag$'
  action: response-js-binary
  script: |
    function rewrite(response) {
      const bytes = response.bodyBytes
      if (response.status === 200 && bytes.length === 2 &&
          bytes[0] === 0x08 && bytes[1] === 0x01) {
        bytes[1] = 0x00
      }
      return response
    }
```

With an endpoint serving `08 01` as `application/x-protobuf`, the client receives `08 00`. To inspect the two bytes, run `curl --http1.1 -sS https://probe.example.test/flag | od -An -tx1` on the connected device.

The YouTube example contains the native binary response rule for `browse`, `next`, `player`, `search`, `reel/reel_watch_sequence`, `guide`, `account/get_setting` and `get_watch`. The inline script starts with the upstream revision and options, including the default `captionLang: "off"`. [YouTube rule](examples/youtube-response.yaml) · [Bundled licenses](examples/youtube-response.LICENSE)

1. Open the active profile’s YAML. If it has no `mitm` section, copy the example’s entire `mitm` block.
2. If the section exists, enable it and include TCP port 443 alongside the current ports. Add `youtubei.googleapis.com` to an existing restricted domain list. An empty or omitted domain list already covers the host.
3. When merging into an existing section, copy the example’s single `response-js-binary` rule, including the indented `script: |` contents, into `mitm.rules`. Place it before any broader response rule that matches those paths. Save the profile and check the local CA trust status.
4. To record execution messages, choose **Info** in **Logs** before opening YouTube through the VPN, then search for `response-js-binary`. In **Logs → MITM Logs**, search for the API hostname to inspect the matched rewrite. The rule sees HTTPS over TCP. A client connection using QUIC over UDP bypasses MITM.

For a complete profile instead of a single rule, use the [direct routing example](examples/youtube-ads-direct.yaml) or the [Quantumult X adaptation with a proxy group](examples/youtube-ads-qx.yaml). Both include the response script above.

An optional Zhihu example contains 11 text-response rules for feeds, recommendations and client settings. Its `mitm.domain` lists the five Zhihu hosts used by those rules. [Zhihu rules](examples/zhihu-response.yaml)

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

Each phase stops on its first matching terminal rule. Returning early, skipping an ineligible message or rejecting a script result ends processing for that phase. Put specific URL patterns before broader ones, and combine script edits that need to run together in one function. The example patterns end in `$`, so a query string or trailing slash changes the match.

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

- An empty body can still run a script and change headers. Each binary action requires a recognized binary media type even for an empty body. For a message with a body, the engine checks eligibility **before** calling the function, even if the script only changes headers.
- Text-mode scripts support UTF-8 text, JSON, XML, Atom, XHTML and form-encoded data. A request body needs a known positive length. A response body may have unknown length. Text and binary scripts use the single encodings listed under Actions. Header-only changes preserve the encoded body.
- Each binary action accepts protobuf media types (`application/x-protobuf`, `application/protobuf`, `application/vnd.google.protobuf` and application subtypes ending in `+protobuf`) and `application/octet-stream`. Unchanged bytes retain their original wire encoding. Changed bytes are sent uncompressed with the new length. Wire data, decoded data and the returned body each have a 1 MiB limit. Event streams, partial responses (206 or `Content-Range`) and unsupported encodings skip the script. A returned body change on a message with trailers is rejected.
- Inline profile scripts can contain up to 256 KiB of UTF-8 source; scripts in the module catalog can contain up to 2 MiB. Each invocation has a 16 MiB heap and a wall-clock deadline of 250 ms, extended to 5 s for a script with declared network hosts. Waiting to open script storage or acquire its transaction lock counts toward the deadline. When the deadline expires, the HTTP message passes through. A storage write that has already started committing can finish in the background. Rewrite rules and script jobs share three execution slots. A message that cannot obtain a slot within 250 ms passes through.
- An exception, timeout or invalid result discards all edits to that message, including earlier assignments in the same call. A successful request rewrite has already reached the origin by the time the response script runs.

## Viewing MITM logs

Open **Logs → MITM Logs** to view the 100 most recent matched rewrites on this device, including after disconnecting. Tap an entry to compare HTTP start lines, headers and body previews. A reject or redirect shows the incoming request and the response generated locally. Use the trash button to clear the history.

Each side shows up to 16 KiB of decoded text or 256 bytes in hexadecimal for binary bodies. Header-only and streaming messages can show an unread body because the logger uses bytes already read by the rewrite. Common credential headers and sensitive URL query parameters are masked. Body previews retain application data. During bursts, the writer keeps newer records if its queue fills.

In **Logs**, select the minimum level you want to record before sending the request. ProxyCat uses this level for the live log and the session’s saved `mihomo-*.log`, overriding the profile’s `log-level` at runtime. The default is **Warning**. Search for `[MITM]` to see connection and rule events, or search for the action name, such as `response-js-binary`, to follow a script. Script diagnostics identify the host and use fixed error descriptions.

| Level | Example text | What to check |
|---|---|---|
| Info | `applied changes` or `completed without changes` | The first means the engine accepted an edit. For the second, check the guard conditions and whether the returned values already matched the input. |
| Warning | `JavaScript did not initialize rewrite(message)` or `JavaScript returned an invalid message` | Check the function name and the full return object, including the header arrays. |
| Warning | `JavaScript execution failed`, `JavaScript execution timed out` or `rejected: transport header changed` | Check for exceptions (for example, malformed JSON), expensive work or edits to managed headers. |
| Debug | `skipped: unsupported body type, encoding or size` or `skipped: execution slot unavailable` | Check the body’s media type, encoding and size, or retry with fewer concurrent requests. |

If there is no script event even at Debug level, check the active profile, domain and port, the complete URL for that phase and any higher-priority rules. For ordinary rewrite actions, Info includes the matched action. TLS handshake failures appear as warnings.

## iOS Notes

For ProxyCat profiles, keep `tun.enable: true`; the Network Extension still owns the TUN file descriptor and route setup. Do not add `tun.file-descriptor` manually.

MITM only changes traffic that matches an enabled profile or module scope. Normal routing, proxy selection, rules, and the native Proxies / Connections views continue to use the rest of the active mihomo profile.

On iOS and macOS, the VPN extension sets `dns.enhanced-mode` to `redir-host` each time it starts or reloads the active profile. This overrides `fake-ip` in the YAML whether MITM is enabled or disabled.
