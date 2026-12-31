//! Single-link import. Field mappings and SIP003 option handling adapted from
//! meow-config/src/{provider_payload,proxy_parser}.rs at 5ace5397, MIT,
//! Copyright (c) 2026 Max Lv. See meow-rs/LICENSE. Those helpers are private
//! and the subscription parser logs and skips malformed lines. Never log a
//! pasted link or include credentials in an error.
use anyhow::{bail, ensure, Context, Result};
use base64::{engine::general_purpose as b64, Engine as _};
use serde_json::{json, Value};
use std::collections::BTreeMap;
use url::Url;

type Params = BTreeMap<String, String>;

fn decoded(s: &str) -> Result<String> {
    Ok(urlencoding::decode(s)?.into_owned())
}

fn base64(s: &str) -> Result<String> {
    for engine in [
        b64::STANDARD,
        b64::STANDARD_NO_PAD,
        b64::URL_SAFE,
        b64::URL_SAFE_NO_PAD,
    ] {
        if let Ok(bytes) = engine.decode(s) {
            return Ok(String::from_utf8(bytes)?);
        }
    }
    bail!("Invalid base64")
}

fn enabled(value: &str) -> bool {
    matches!(
        value.to_ascii_lowercase().as_str(),
        "1" | "true" | "yes" | "on" | "tls"
    )
}

fn param<'a>(params: &'a Params, key: &str) -> &'a str {
    params.get(key).map_or("", String::as_str)
}

pub(super) fn parse(link: &str) -> Result<Value> {
    parse_one(link.trim()).map_err(|_| anyhow::anyhow!("Invalid or unsupported node link"))
}

fn parse_one(link: &str) -> Result<Value> {
    ensure!(
        link.len() <= 1 << 20 && !link.chars().any(char::is_control),
        "Invalid link"
    );
    let (scheme, body) = link.split_once("://").context("Missing scheme")?;
    let scheme = scheme.to_ascii_lowercase();
    let kind = match scheme.as_str() {
        "vless\\" => "vless",
        "hy2" => "hysteria2",
        "https" => "http",
        "socks" | "socks5h" => "socks5",
        kind @ ("http" | "socks5" | "ss" | "vmess" | "vless" | "trojan" | "anytls"
        | "hysteria2" | "tuic") => kind,
        _ => bail!("Unsupported protocol"),
    };
    let (body, fragment) = body.split_once('#').unwrap_or((body, ""));
    let (authority, query) = body.split_once('?').unwrap_or((body, ""));
    let mut name = decoded(fragment)?;
    let mut params = Params::new();
    for part in query.split('&').filter(|s| !s.is_empty()) {
        let (k, v) = part.split_once('=').unwrap_or((part, ""));
        let key = decoded(k)?.to_ascii_lowercase();
        let val = if matches!(key.as_str(), "remark" | "remarks") {
            decoded(&v.replace('+', " "))?
        } else {
            decoded(v)?
        };
        ensure!(params.insert(key, val).is_none(), "Ambiguous link");
    }
    let mut node = json!({"type":kind});
    if kind == "vmess" && !authority.contains('@') {
        vmess_payload(authority, &mut node, &mut params, &mut name)?;
    } else {
        endpoint(&scheme, kind, authority, &mut node)?;
    }
    let p = |key: &str| param(&params, key);
    if name.is_empty() {
        name = p("remarks").to_owned();
    }
    if name.is_empty() {
        name = p("remark").to_owned();
    }
    let server = node["server"].as_str().context("Missing host")?;
    ensure!(
        !server.is_empty()
            && !server.chars().any(char::is_whitespace)
            && matches!(node["port"].as_u64(), Some(1..=65535)),
        "Missing endpoint"
    );
    if name.is_empty() {
        name = server.into();
    }
    node["name"] = name.into();
    if let Some(id) = node["uuid"].as_str() {
        uuid::Uuid::parse_str(id)?;
    }
    if matches!(
        kind,
        "ss" | "vless" | "vmess" | "trojan" | "socks5" | "anytls" | "hysteria2"
    ) {
        node["udp"] = if !p("udp").is_empty() {
            enabled(p("udp")).into()
        } else {
            true.into()
        };
    }
    if kind == "ss" {
        if let Some(plugin) = params.get("plugin") {
            plugin_options(&mut node, plugin)?;
        }
        return Ok(node);
    }
    if scheme == "https" {
        node["tls"] = true.into();
    }
    if matches!(kind, "vless" | "vmess" | "trojan") {
        transport(&mut node, kind, &params)?;
    }
    if kind == "tuic" {
        tuic(&mut node, &params)?;
    }
    if kind == "hysteria2" {
        for key in ["obfs", "obfs-password", "up", "down", "ports"] {
            if !p(key).is_empty() {
                node[key] = p(key).into();
            }
        }
    }
    let pin = [
        "pinsha256",
        "pin-sha256",
        "pin_sha256",
        "pcs",
        "hpkp",
        "fingerprint",
    ]
    .into_iter()
    .map(p)
    .find(|v| !v.is_empty());
    if let Some(pin) = pin {
        ensure!(
            matches!(kind, "anytls" | "hysteria2"),
            "Unsupported certificate policy"
        );
        node["fingerprint"] = pin.into();
    }
    let sni = ["sni", "peer", "servername"]
        .into_iter()
        .map(p)
        .find(|v| !v.is_empty());
    let v = matches!(kind, "vless" | "vmess");
    if let Some(host) = sni {
        node[if v { "servername" } else { "sni" }] = host.into();
    } else if kind == "vmess" && node["tls"] == true && !p("host").is_empty() {
        node["servername"] = p("host").into();
    }
    if !matches!(kind, "http" | "socks5") {
        if [
            "allowinsecure",
            "allow_insecure",
            "allow-insecure",
            "insecure",
        ]
        .into_iter()
        .any(|k| enabled(p(k)))
        {
            node["skip-cert-verify"] = true.into();
        }
        if !p("alpn").is_empty() {
            node["alpn"] = json!(p("alpn")
                .split(',')
                .map(str::trim)
                .filter(|v| !v.is_empty())
                .collect::<Vec<_>>());
        }
        if !p("fp").is_empty() && !matches!(kind, "tuic" | "hysteria2") {
            node["client-fingerprint"] = p("fp").into();
        }
    }
    Ok(node)
}

fn vmess_payload(
    authority: &str,
    node: &mut Value,
    params: &mut Params,
    name: &mut String,
) -> Result<()> {
    let data: Value = serde_json::from_str(&base64(authority)?)?;
    let value = |k: &str| -> String {
        match &data[k] {
            Value::String(v) => v.clone(),
            Value::Number(_) | Value::Bool(_) => data[k].to_string(),
            _ => String::new(),
        }
    };
    if !value("ps").is_empty() {
        *name = value("ps");
    }
    node["server"] = value("add").into();
    node["port"] = value("port").parse::<u16>()?.into();
    node["uuid"] = value("id").into();
    for (src, key) in [
        ("aid", "alterid"),
        ("alterId", "alterid"),
        ("net", "type"),
        ("scy", "cipher"),
        ("host", "host"),
        ("path", "path"),
        ("tls", "tls"),
        ("sni", "sni"),
        ("fp", "fp"),
        ("alpn", "alpn"),
        ("allowInsecure", "allowinsecure"),
        ("skip-cert-verify", "insecure"),
        ("pinSHA256", "pinsha256"),
        ("pinsha256", "pinsha256"),
        ("hpkp", "hpkp"),
        ("pcs", "pcs"),
        ("fingerprint", "fingerprint"),
    ] {
        let val = value(src);
        if !val.is_empty() {
            params.insert(key.into(), val);
        }
    }
    Ok(())
}

fn endpoint(scheme: &str, kind: &str, authority: &str, node: &mut Value) -> Result<()> {
    let encoded = matches!(kind, "vless" | "ss") && !authority.contains('@');
    let raw = if encoded {
        base64(authority.trim_end_matches('/'))?
    } else {
        authority.into()
    };
    if encoded {
        ensure!(
            !raw.contains(['#', '\r', '\n', '?']),
            "Invalid encoded authority"
        );
    }
    let (user, endpoint) = raw.rsplit_once('@').unwrap_or(("", &raw));
    ensure!(
        !user.contains('@')
            && !endpoint.trim_end_matches('/').contains('/')
            && !endpoint.contains(['\\', '@']),
        "Invalid authority"
    );
    let url = Url::parse(&format!("proxy://{endpoint}"))?;
    let host = url
        .host_str()
        .context("Missing host")?
        .trim_matches(['[', ']']);
    let port = url
        .port()
        .or(match scheme {
            "http" => Some(80),
            "https" | "hy2" | "hysteria2" => Some(443),
            "socks" | "socks5" | "socks5h" => Some(1080),
            _ => None,
        })
        .context("Missing port")?;
    node["server"] = host.into();
    node["port"] = port.into();
    let raw_user = user;
    let user = if encoded {
        user.to_owned()
    } else {
        decoded(user)?
    };
    ensure!(
        !user.is_empty() || matches!(kind, "http" | "socks5"),
        "Missing user info"
    );
    match kind {
        "vless" | "vmess" => {
            let id = if let Some((cipher, id)) = user.split_once(':') {
                ensure!(
                    matches!(cipher.to_ascii_lowercase().as_str(), "" | "auto" | "none"),
                    "Unsupported cipher"
                );
                id
            } else {
                &user
            };
            node["uuid"] = id.into();
        }
        "trojan" | "anytls" | "hysteria2" => node["password"] = user.into(),
        "tuic" | "ss" | "http" | "socks5" => {
            if !user.is_empty() {
                // Split escaped URL credentials before decoding their individual components.
                let (id, password) = if !encoded
                    && matches!(kind, "http" | "socks5" | "tuic")
                    && raw_user.contains(':')
                {
                    let (id, password) = raw_user.split_once(':').context("Missing password")?;
                    (decoded(id)?, decoded(password)?)
                } else {
                    let auth = if user.contains(':') {
                        user
                    } else {
                        base64(&user)?
                    };
                    let (id, password) = auth.split_once(':').context("Missing password")?;
                    (id.to_owned(), password.to_owned())
                };
                ensure!(!id.is_empty() && !password.is_empty(), "Empty credentials");
                node[match kind {
                    "ss" => "cipher",
                    "tuic" => "uuid",
                    _ => "username",
                }] = id.into();
                node["password"] = password.into();
            }
        }
        _ => unreachable!(),
    }
    Ok(())
}

fn transport(node: &mut Value, kind: &str, params: &Params) -> Result<()> {
    let p = |k: &str| param(params, k);
    let security = p("security");
    if kind == "trojan" {
        ensure!(matches!(security, "" | "tls"), "Invalid Trojan transport");
    } else {
        ensure!(
            matches!(p("tls"), "" | "tls" | "true" | "1" | "false" | "0" | "none"),
            "Invalid tls"
        );
        ensure!(
            matches!(security, "" | "none" | "tls" | "reality" | "xtls"),
            "Invalid security"
        );
        if enabled(p("tls")) || matches!(security, "tls" | "reality" | "xtls") {
            node["tls"] = true.into();
        }
    }
    if kind == "vmess" {
        node["cipher"] = if p("cipher").is_empty() {
            "auto"
        } else {
            p("cipher")
        }
        .into();
        if !p("alterid").is_empty() {
            node["alterId"] = p("alterid").parse::<u64>()?.into();
        }
    }
    if security == "reality" || !p("pbk").is_empty() || !p("pqv").is_empty() || !p("sid").is_empty()
    {
        ensure!(
            kind == "vless" && matches!(security, "" | "reality") && !p("pbk").is_empty(),
            "Invalid Reality parameters"
        );
        node["tls"] = true.into();
        let mut reality = json!({"public-key":p("pbk")});
        if !p("sid").is_empty() {
            reality["short-id"] = p("sid").into();
        }
        if !p("pqv").is_empty() {
            reality["mldsa65-verify"] = p("pqv").into();
        }
        node["reality-opts"] = reality;
        // Shadowrocket omits fp. The kernel requires an explicit fingerprint
        // for REALITY and uses Chrome as its default ClientHello profile.
        if p("fp").is_empty() {
            node["client-fingerprint"] = "chrome".into();
        }
    }
    if kind == "vless" {
        if !p("encryption").is_empty() {
            node["encryption"] = p("encryption").into();
        }
        if !p("flow").is_empty() {
            node["flow"] = p("flow").into();
        } else if p("xtls") == "2" {
            node["flow"] = "xtls-rprx-vision".into();
        }
    }
    let network = match p("type") {
        "" | "tcp" => return Ok(()),
        "ws" => "ws",
        "http" | "h2" if kind == "vless" => "h2",
        "grpc" | "httpupgrade" if kind == "vless" => p("type"),
        "xhttp" | "splithttp" if kind == "vless" => "xhttp",
        _ => bail!("Unsupported transport"),
    };
    node["network"] = network.into();
    let mut opts = json!({});
    let host = p("host");
    let path = p("path");
    if network == "grpc" {
        opts["grpc-service-name"] = if p("servicename").is_empty() {
            path
        } else {
            p("servicename")
        }
        .into();
    } else {
        if !path.is_empty() {
            opts["path"] = path.into();
        }
        if !host.is_empty() {
            match network {
                "ws" => opts["headers"] = json!({"Host":host}),
                "h2" => opts["host"] = json!([host]),
                _ => opts["host"] = host.into(),
            }
        }
        if network == "ws" && !p("ed").is_empty() {
            opts["max-early-data"] = p("ed").parse::<u32>()?.into();
        }
        if network == "xhttp" && !p("mode").is_empty() {
            opts["mode"] = p("mode").into();
        }
    }
    let key = if network == "httpupgrade" {
        "http-upgrade"
    } else {
        network
    };
    node[format!("{key}-opts")] = opts;
    Ok(())
}

fn tuic(node: &mut Value, params: &Params) -> Result<()> {
    for (key, val) in params {
        if val.is_empty() {
            continue;
        }
        match key.replace('_', "-").as_str() {
            "certificate" | "private-key" | "name-cert-verify" | "ca" | "ca-str" | "ech-opts" => {
                bail!("Unsupported TUIC policy")
            }
            "congestion-control" | "congestion-controller" => {
                node["congestion-controller"] = val.clone().into()
            }
            "udp-relay-mode" => {
                ensure!(
                    matches!(val.as_str(), "native" | "quic"),
                    "Invalid TUIC relay"
                );
                node["udp-relay-mode"] = val.clone().into();
            }
            "ip" => node["ip"] = val.clone().into(),
            k @ ("heartbeat-interval" | "udp-over-stream-version") => {
                node[k] = val.parse::<u64>()?.into()
            }
            k @ ("reduce-rtt" | "disable-sni" | "udp-over-stream") => node[k] = enabled(val).into(),
            _ => {}
        }
    }
    ensure!(
        node["udp-over-stream"] != true || node["udp-over-stream-version"] == 2,
        "Expected TUIC UDP-over-stream v2"
    );
    Ok(())
}

fn plugin_options(node: &mut Value, plugin: &str) -> Result<()> {
    let (name, options) = plugin.split_once(';').unwrap_or((plugin, ""));
    let name = match name {
        "obfs-local" | "simple-obfs" | "obfs" => "obfs",
        "v2ray-plugin" | "gost-plugin" | "shadow-tls" | "restls" | "jls" | "kcptun"
        | "ech-tls-tunnel" => name,
        _ => bail!("Unsupported plugin"),
    };
    node["plugin"] = name.into();
    let mut opts = json!({});
    let mut headers = serde_json::Map::new();
    if name == "v2ray-plugin" {
        opts["mode"] = "websocket".into();
    }
    for (key, value) in parse_sip003_string_opts(options) {
        let key = match (name, key.as_str()) {
            ("obfs", "obfs") => "mode",
            ("obfs", "obfs-host") => "host",
            (_, key) => key,
        };
        if key == "headers" {
            bail!("Invalid plugin option");
        } else if key == "header" {
            let (k, v) = value
                .as_deref()
                .and_then(|v| v.split_once(':'))
                .context("Invalid header")?;
            let k = k.trim();
            ensure!(!k.is_empty(), "Invalid header");
            headers.insert(k.to_owned(), v.trim().into());
        } else if name == "v2ray-plugin" && matches!(key, "tls" | "mux" | "skip-cert-verify") {
            opts[key] = match value.as_deref() {
                None | Some("true" | "1") => true.into(),
                Some("false" | "0") => false.into(),
                Some(n) if key == "mux" => (n.parse::<u32>()? > 0).into(),
                _ => bail!("Invalid plugin flag"),
            };
        } else {
            opts[key] = value.map_or(Value::Bool(true), Value::String);
        }
    }
    if !headers.is_empty() {
        opts["headers"] = Value::Object(headers);
    }
    node["plugin-opts"] = opts;
    Ok(())
}

fn parse_sip003_string_opts(raw: &str) -> Vec<(String, Option<String>)> {
    let mut out = Vec::new();
    let mut cur = String::new();
    let mut split_idx: Option<usize> = None;
    let mut chars = raw.chars();
    let flush = |out: &mut Vec<(String, Option<String>)>,
                 cur: &mut String,
                 split_idx: &mut Option<usize>| {
        if let Some(idx) = split_idx.take() {
            let k = cur[..idx].trim().to_string();
            let v = cur[idx + 1..].trim().to_string();
            if !k.is_empty() {
                out.push((k, Some(v)));
            }
        } else {
            let k = cur.trim().to_string();
            if !k.is_empty() {
                out.push((k, None));
            }
        }
        cur.clear();
    };
    while let Some(c) = chars.next() {
        if c == '\\' {
            match chars.next() {
                Some(esc @ (';' | '=' | '\\')) => cur.push(esc),
                Some(other) => {
                    cur.push('\\');
                    cur.push(other);
                }
                None => cur.push('\\'),
            }
        } else if c == ';' {
            flush(&mut out, &mut cur, &mut split_idx);
        } else if c == '=' && split_idx.is_none() {
            split_idx = Some(cur.len());
            cur.push('=');
        } else {
            cur.push(c);
        }
    }
    flush(&mut out, &mut cur, &mut split_idx);
    out
}
