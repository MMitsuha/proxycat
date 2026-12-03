# MITM HTTPS Rewriting

ProxyCat supports mihomo's `mitm` configuration block for HTTP and HTTPS rewrite rules. MITM is disabled by default and only runs for the active profile when both conditions are true:

- `mitm.enable` is `true`.
- The intercepted TCP destination port is listed in `mitm.ports`.

If `mitm.domain` is configured, mihomo also prefilters the connection by TLS SNI or HTTP Host before MITM handling. If `mitm.domain` is empty, matching is port-only.

UDP traffic, inner MITM upstream legs, traffic on unlisted ports, and traffic outside the configured domain filter bypass MITM.

## Editing a profile on iOS

In Profiles, swipe right on a profile and tap **MITM**. The first section shows the profile switch and the local certificate trust status. Open **Domain Filter** to paste one domain expression per line, or **Ports** to paste a comma-, space-, or newline-separated list. Tap **Reorder** and drag a rule to change its priority within its request or response phase.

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

`url` is a regular expression matched against the request URL after MITM handling starts. Request rules and response rules are evaluated in profile order, and the first matching rule in each phase is used.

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

In the MITM rule editor, select **Request JavaScript** or **Response JavaScript** and edit the function. In YAML, put the same source in the rule’s `script` field. The following rules add a header to the request and change a field in the JSON response. Include the service port in `mitm.ports`.

```yaml
mitm:
  enable: true
  domain: [localhost]
  ports: [8080]
  rules:
    - url: '^http://localhost:8080/settings$'
      action: request-js
      script: |
        function rewrite(request) {
          request.headers["X-Preview"] = ["dark"]
          return request
        }
    - url: '^http://localhost:8080/settings$'
      action: response-js
      script: |
        function rewrite(response) {
          const settings = JSON.parse(response.body)
          settings.theme = "dark"
          response.body = JSON.stringify(settings)
          return response
        }
```

Each matching message gets a fresh JavaScript environment. Return the complete message synchronously. The following fields are available.

| Field | Request | Response |
|---|---|---|
| `url` | Absolute URL. The path and query can change within the original origin. | URL of the forwarded request, read-only. |
| `method` | HTTP method. HEAD retains its method and body semantics. | |
| `status` | | Numeric HTTP status. |
| `headers` | Object mapping header names to arrays of string values. | Same format, including repeated fields such as `Set-Cookie`. |
| `body` | UTF-8 text, or an empty string for an absent body. | UTF-8 text. Supported gzip bodies are decoded before the call. |

The script actions run on every message whose URL matches a rule; matching alone is enough. Request rules and response rules are evaluated independently, so one URL can use either phase or both.

The engine manages framing and routing headers, including `Host`, `Content-Encoding` and `Content-Length`. Return the original values for these fields. After a successful body change, the engine sets the encoded byte length. The body size, content type and encoding limits above also apply to script rules. When the body is ineligible, the whole message passes through. A script exception, timeout or invalid result discards all edits to that message.

Scripts can contain up to 64 KiB of UTF-8 source. A single execution has a 250 ms deadline and a 16 MiB JavaScript heap budget. To bound memory use in the tunnel extension, up to three scripts at a time can buffer a message and execute. A message that waits longer than 250 ms for a free slot passes through.

## Viewing MITM logs

In **Logs**, select **Info** and search for `[MITM]` to see the connection protocol, destination host, and matched rewrite actions. Search for `request-js` or `response-js` to follow one phase. A completed script reports whether it applied changes. Warnings identify failures such as a TLS handshake error, script timeout, or invalid return value. Select **Debug** to also see why a matched script was skipped, for example when the body is too large or the execution slot is busy.

The same events are available in the saved `mihomo-*.log` for the session. Rule diagnostics include only the hostname from the URL and use fixed descriptions for script errors.

## iOS Notes

For ProxyCat profiles, keep `tun.enable: true`; the Network Extension still owns the TUN file descriptor and route setup. Do not add `tun.file-descriptor` manually.

MITM only changes traffic that matches the `mitm` block. Normal routing, proxy selection, rules, and the native Proxies / Connections views continue to use the rest of the active mihomo profile.

On iOS and macOS, the VPN extension sets `dns.enhanced-mode` to `redir-host` each time it starts or reloads the active profile. This overrides `fake-ip` in the YAML whether MITM is enabled or disabled.
