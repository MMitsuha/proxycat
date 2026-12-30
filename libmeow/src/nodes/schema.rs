//! Options consumed by meow-config::proxy_parser with libmeow's Cargo features.
//! The same descriptors drive the Swift controls and decoding of form changes.
use anyhow::{ensure, Context, Result};
use serde::Serialize;
use serde_json::Value;
use std::{collections::BTreeMap, sync::LazyLock};

#[derive(Default, Serialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct Field {
    key: &'static str,
    kind: &'static str,
    required: bool,
    item_kind: Option<&'static str>,
    choices: &'static [&'static str],
    children: Vec<Field>,
}

fn field(key: &'static str, kind: &'static str) -> Field {
    Field {
        key,
        kind,
        ..Default::default()
    }
}
fn text(key: &'static str) -> Field {
    field(key, "string")
}
fn int(key: &'static str) -> Field {
    field(key, "integer")
}
fn flag(key: &'static str) -> Field {
    field(key, "bool")
}
fn choice(key: &'static str, choices: &'static [&'static str]) -> Field {
    Field {
        choices,
        ..text(key)
    }
}
fn list(key: &'static str, kind: &'static str) -> Field {
    Field {
        item_kind: Some(kind),
        ..field(key, "array")
    }
}
fn object(key: &'static str, children: Vec<Field>) -> Field {
    Field {
        children,
        ..field(key, "object")
    }
}
fn required(field: Field) -> Field {
    Field {
        required: true,
        ..field
    }
}

pub(super) static SCHEMA: LazyLock<BTreeMap<&'static str, Vec<Field>>> = LazyLock::new(|| {
    let mut schema = BTreeMap::new();
    for kind in [
        "direct",
        "dns",
        "rematch",
        "ss",
        "http",
        "socks5",
        "trojan",
        "vless",
        "vmess",
        "snell",
        "anytls",
        "hysteria2",
        "tuic",
        "wireguard",
        "masque",
        "trusttunnel",
    ] {
        let mut fields = vec![required(text("name")), required(text("type"))];
        if !matches!(kind, "dns" | "direct" | "rematch") {
            fields.push(required(text("server")));
            fields.push(if kind == "hysteria2" {
                int("port")
            } else {
                required(int("port"))
            });
        }
        match kind {
            "direct" => fields.extend([int("connect-timeout"), field("dns", "any")]),
            "rematch" => fields.extend([text("target-rematch-name"), text("target-sub-rule")]),
            "dns" => {}
            "ss" => fields.extend([
                required(text("cipher")),
                required(text("password")),
                text("client-fingerprint"),
                choice(
                    "plugin",
                    &[
                        "obfs",
                        "v2ray-plugin",
                        "gost-plugin",
                        "shadow-tls",
                        "restls",
                        "jls",
                        "kcptun",
                        "ech-tls-tunnel",
                    ],
                ),
                object(
                    "plugin-opts",
                    vec![
                        text("mode"),
                        text("host"),
                        text("path"),
                        flag("tls"),
                        flag("mux"),
                        text("password"),
                        flag("skip-cert-verify"),
                        object("headers", vec![]),
                    ],
                ),
            ]),
            "http" | "socks5" => {
                fields.extend([
                    text("username"),
                    text("password"),
                    flag("tls"),
                    text("sni"),
                    text("servername"),
                    flag("skip-cert-verify"),
                ]);
                if kind == "http" {
                    fields.push(object("headers", vec![]));
                }
            }
            "snell" => fields.extend([
                required(text("psk")),
                int("version"),
                flag("reuse"),
                object(
                    "obfs-opts",
                    vec![choice("mode", &["off", "http", "tls"]), text("host")],
                ),
            ]),
            "trojan" => fields.push(required(text("password"))),
            "vmess" => fields.extend([
                required(text("uuid")),
                choice(
                    "cipher",
                    &["auto", "aes-128-gcm", "chacha20-poly1305", "none"],
                ),
                int("alterId"),
                flag("tls"),
            ]),
            "vless" => fields.extend([
                required(text("uuid")),
                flag("tls"),
                text("encryption"),
                text("flow"),
                object(
                    "reality-opts",
                    vec![
                        text("public-key"),
                        text("short-id"),
                        text("mldsa65-verify"),
                        flag("support-x25519mlkem768"),
                    ],
                ),
                object("h2-opts", vec![list("host", "string"), text("path")]),
                object("grpc-opts", vec![text("grpc-service-name")]),
                object(
                    "http-upgrade-opts",
                    vec![text("host"), text("path"), object("headers", vec![])],
                ),
                object(
                    "xhttp-opts",
                    vec![
                        text("host"),
                        text("path"),
                        choice("mode", &["auto", "stream-up", "stream-one", "packet-up"]),
                        object("headers", vec![]),
                        flag("no-grpc-header"),
                        field("x-padding-bytes", "any"),
                    ],
                ),
            ]),
            "anytls" => fields.extend([
                required(text("password")),
                text("fingerprint"),
                text("name-cert-verify"),
                int("idle-session-check-interval"),
                int("idle-session-timeout"),
                int("min-idle-session"),
                flag("disable-reuse"),
            ]),
            "hysteria2" => fields.extend([
                required(text("password")),
                text("ports"),
                field("hop-interval", "any"),
                field("up", "any"),
                field("down", "any"),
                text("fingerprint"),
                choice("obfs", &["salamander", "gecko"]),
                text("obfs-password"),
                int("obfs-min-packet-size"),
                int("obfs-max-packet-size"),
                flag("fast-open"),
                int("quic-connections"),
                int("initial-stream-receive-window"),
                int("max-stream-receive-window"),
                int("initial-connection-receive-window"),
                int("max-connection-receive-window"),
            ]),
            "tuic" => fields.extend([
                required(text("uuid")),
                required(text("password")),
                text("ip"),
                flag("disable-sni"),
                choice(
                    "congestion-controller",
                    &["cubic", "new_reno", "bbr", "bbr_meta_v1", "bbr_meta_v2"],
                ),
                choice("udp-relay-mode", &["native", "quic"]),
                flag("udp-over-stream"),
                int("udp-over-stream-version"),
                flag("reduce-rtt"),
                int("heartbeat-interval"),
            ]),
            "wireguard" | "masque" => {
                fields.extend([
                    required(text("private-key")),
                    required(text("public-key")),
                    text("ip"),
                    text("ipv6"),
                    int("mtu"),
                ]);
                if kind == "wireguard" {
                    fields.extend([
                        text("pre-shared-key"),
                        list("allowed-ips", "string"),
                        list("reserved", "integer"),
                        flag("remote-dns-resolve"),
                        list("dns", "string"),
                        int("persistent-keepalive"),
                    ]);
                } else {
                    fields.extend([
                        text("sni"),
                        int("handshake-timeout"),
                        choice("network", &["quic"]),
                        choice(
                            "congestion-controller",
                            &["cubic", "new_reno", "bbr", "bbr_meta_v2"],
                        ),
                    ]);
                }
            }
            "trusttunnel" => fields.extend([
                required(text("username")),
                required(text("password")),
                text("name-cert-verify"),
                text("platform"),
                text("app-name"),
                object("headers", vec![]),
                int("max-connections"),
                int("max-streams"),
                int("min-streams"),
                flag("health-check"),
            ]),
            _ => unreachable!(),
        }
        if matches!(
            kind,
            "trojan" | "vmess" | "vless" | "anytls" | "trusttunnel" | "hysteria2" | "tuic"
        ) {
            fields.extend([
                text(if matches!(kind, "vmess" | "vless") {
                    "servername"
                } else {
                    "sni"
                }),
                flag("skip-cert-verify"),
                list("alpn", "string"),
            ]);
            if !matches!(kind, "tuic" | "hysteria2") {
                fields.push(text("client-fingerprint"));
            }
        }
        if matches!(kind, "vmess" | "vless" | "trojan") {
            let networks: &'static [&str] = if kind == "vless" {
                &["tcp", "ws", "grpc", "h2", "httpupgrade", "xhttp"]
            } else {
                &["tcp", "ws"]
            };
            fields.extend([
                choice("network", networks),
                object(
                    "ws-opts",
                    vec![
                        text("path"),
                        object("headers", vec![]),
                        int("max-early-data"),
                        text("early-data-header-name"),
                    ],
                ),
            ]);
        }
        if matches!(kind, "http" | "socks5" | "vmess" | "vless" | "trojan") {
            fields.push(object("ech-opts", vec![flag("enable"), text("config")]));
        }
        if matches!(kind, "vmess" | "vless" | "trojan" | "ss") {
            fields.push(object(
                "smux",
                vec![
                    flag("enabled"),
                    choice("protocol", &["h2mux", "smux", "yamux"]),
                    int("max-connections"),
                    int("max-streams"),
                    int("min-streams"),
                    flag("padding"),
                    flag("only-tcp"),
                ],
            ));
        }
        if !matches!(kind, "dns" | "rematch") {
            if kind != "http" {
                fields.push(flag("udp"));
            }
            if kind != "direct" {
                fields.push(text("dialer-proxy"));
            }
            fields.extend([
                text("interface-name"),
                int("routing-mark"),
                flag("tfo"),
                flag("mptcp"),
                choice(
                    "ip-version",
                    &["dual", "ipv4", "ipv6", "ipv4-prefer", "ipv6-prefer"],
                ),
            ]);
        }
        schema.insert(kind, fields);
    }
    schema
});

pub(super) fn options(protocol: &str) -> Result<&'static [Field]> {
    let protocol = if protocol == "WireGuard" {
        "wireguard"
    } else {
        protocol
    };
    SCHEMA
        .get(protocol)
        .map(Vec::as_slice)
        .context("Unsupported proxy type in this build")
}

fn descriptor(options: &[Field], key: &str) -> Option<&'static str> {
    options.iter().find(|f| f.key == key).map(|f| f.kind)
}

pub(super) fn project(node: &Value) -> Result<BTreeMap<String, String>> {
    let opts = options(node["type"].as_str().context("Missing proxy type")?)?;
    let mut fields = BTreeMap::new();
    for (key, value) in node.as_object().context("Expected a proxy mapping")? {
        let text = match descriptor(opts, key) {
            Some("string" | "integer" | "bool") if value.is_null() => continue,
            Some("string") => value
                .as_str()
                .with_context(|| format!("Quote the proxy option '{key}' as a string"))?
                .to_owned(),
            Some("integer") if value.is_string() => value.as_str().unwrap_or_default().to_owned(),
            _ => value.to_string(),
        };
        fields.insert(key.clone(), text);
    }
    Ok(fields)
}

pub(super) fn decode(options: &[Field], key: &str, text: &str) -> Result<Value> {
    let kind = descriptor(options, key).unwrap_or("any");
    if kind == "string" {
        return Ok(text.into());
    }
    let value: Value =
        serde_json::from_str(text).with_context(|| format!("Expected JSON for '{key}'"))?;
    let valid = match kind {
        "integer" => value.is_u64() || value.is_i64(),
        "bool" => value.is_boolean(),
        "object" => value.is_object(),
        "array" => value.is_array(),
        _ => true,
    };
    ensure!(valid, "Invalid value type for '{key}'");
    if key == "port" {
        ensure!(
            matches!(value.as_u64(), Some(1..=65535)),
            "Port must be between 1 and 65535"
        );
    }
    Ok(value)
}
