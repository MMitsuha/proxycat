use super::{
    default_proxy_provider_path, default_rule_provider_path, DnsRule, NetworkPlan, Route4, Route6,
    Settings, LOG_LEVELS,
};
use anyhow::Result;
use ipnet::IpNet;
use meow_config::raw::RawConfig;
use serde::Deserialize;
use serde_json::Value;
use std::{
    net::{IpAddr, SocketAddr},
    path::{Component, Path},
};

#[derive(Debug)]
pub(crate) enum ParseError {
    Yaml(String),
    ReservedKey(String),
    ProviderPath(&'static str, String),
    Subscriptions,
    ScopedRoutesUnsupported,
    InvalidRoutes(&'static str, String),
}

impl std::fmt::Display for ParseError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::Yaml(msg) | Self::ProviderPath(_, msg) | Self::InvalidRoutes(_, msg) => {
                f.write_str(msg)
            }
            Self::ReservedKey(_) => f.write_str("Import HTTPS rules separately as Surge modules"),
            Self::Subscriptions => f.write_str("Manage subscriptions in Profiles"),
            Self::ScopedRoutesUnsupported => {
                f.write_str("This profile requests scoped iOS tunnel routes")
            }
        }
    }
}

impl std::error::Error for ParseError {}

fn invalid_routes(subject: &'static str, msg: impl Into<String>) -> anyhow::Error {
    ParseError::InvalidRoutes(subject, msg.into()).into()
}

fn dns_rule(input: &str) -> Result<DnsRule> {
    let (tcp, udp, raw) = match input.split_once("://") {
        Some(("tcp", addr)) => (true, false, addr),
        Some(("udp", addr)) => (false, true, addr),
        Some(_) => return Err(invalid_routes("tun", "Unknown tun.dns-hijack protocol")),
        None => (true, true, input),
    };
    let addr = raw
        .replacen("any:", "0.0.0.0:", 1)
        .parse::<SocketAddr>()
        .map_err(|_| invalid_routes("tun", "Invalid tun.dns-hijack address"))?;
    if addr.port() == 0 {
        return Err(invalid_routes("tun", "Invalid tun.dns-hijack port"));
    }
    Ok(DnsRule { addr, tcp, udp })
}

impl NetworkPlan {
    pub fn hijack(&self, dst: SocketAddr, tcp: bool) -> bool {
        self.dns.iter().any(|r| {
            r.addr.port() == dst.port()
                && (r.addr.ip().is_unspecified() || r.addr.ip() == dst.ip())
                && if tcp { r.tcp } else { r.udp }
        })
    }
}

fn network(raw: &mut RawConfig, settings: &Settings, ios: bool) -> Result<NetworkPlan> {
    let mode = raw.extra.remove("proxycat-ios-route-mode");
    let scoped = match mode.as_ref().map(|v| v.0.as_str()) {
        Some(Some("profile")) if ios => true,
        Some(Some("profile")) => return Err(ParseError::ScopedRoutesUnsupported.into()),
        None | Some(Some("full")) => false,
        _ => {
            return Err(invalid_routes(
                "proxycat-ios-route-mode",
                "Invalid proxycat-ios-route-mode",
            ))
        }
    };
    let tun = raw.tun.take().unwrap_or_default();
    let loopback: Vec<IpAddr> = tun
        .extra
        .get("loopback-address")
        .map(|v| serde_json::from_value(v.0.clone()))
        .transpose()
        .map_err(|_| invalid_routes("tun", "Invalid tun.loopback-address"))?
        .unwrap_or_default();
    if !loopback
        .iter()
        .all(|addr| !addr.is_unspecified() && !addr.is_multicast())
    {
        return Err(invalid_routes("tun", "Invalid loopback address"));
    }
    let mut routes = Vec::<IpNet>::new();
    if scoped {
        if !(tun.route_exclude_address.is_none()
            && !tun
                .extra
                .keys()
                .any(|k| k.contains("route-address") || k.contains("route-exclude")))
        {
            return Err(invalid_routes(
                "tun",
                "Scoped routes require explicit CIDRs only",
            ));
        }
        let rs = tun
            .route_address
            .as_ref()
            .and_then(Value::as_array)
            .ok_or_else(|| invalid_routes("tun", "Scoped routes require tun.route-address"))?;
        if rs.is_empty() {
            return Err(invalid_routes("tun", "Missing tun.route-address"));
        }
        for v in rs {
            routes.push(
                v.as_str()
                    .ok_or_else(|| invalid_routes("tun", "Expected CIDR"))?
                    .parse()
                    .map_err(|_| invalid_routes("tun", "Invalid tun.route-address CIDR"))?,
            );
        }
    } else {
        routes.extend(loopback.iter().copied().map(IpNet::from));
        routes.extend(["0.0.0.0/0".parse::<IpNet>()?, "::/0".parse()?]);
    }
    let mut ipv4 = Vec::new();
    let mut ipv6 = Vec::new();
    for net in routes {
        match net {
            IpNet::V4(n) => ipv4.push(Route4 {
                address: n.network(),
                mask: n.netmask(),
            }),
            IpNet::V6(n) => ipv6.push(Route6 {
                address: n.network(),
                bits: n.prefix_len(),
            }),
        }
    }
    let mut dns = Vec::new();
    let mode = tun
        .extra
        .get("dns-mode")
        .map(|v| {
            v.0.as_str()
                .ok_or_else(|| invalid_routes("tun", "Invalid tun.dns-mode"))
        })
        .transpose()?
        .unwrap_or("hijack");
    if !matches!(mode, "disabled" | "hijack" | "") {
        return Err(invalid_routes(
            "tun",
            "Unsupported tun.dns-mode (expected hijack or disabled)",
        ));
    }
    for input in tun.dns_hijack.iter().flatten() {
        dns.push(dns_rule(input)?);
    }
    if mode == "disabled" && !dns.is_empty() {
        return Err(invalid_routes(
            "tun",
            "tun.dns-mode disabled conflicts with tun.dns-hijack",
        ));
    }
    let install_dns = !scoped && mode != "disabled";
    if install_dns {
        // These two addresses belong to the extension, even when arbitrary
        // third-party DNS destinations are excluded from interception.
        dns.push(dns_rule("198.18.0.2:53")?);
        dns.push(dns_rule("[fd00:7f::2]:53")?);
    }
    Ok(NetworkPlan {
        scoped,
        ipv4,
        ipv6,
        hide_badge: !scoped && settings.hide_vpn_icon,
        install_dns,
        loopback,
        dns,
    })
}

fn validate_relative_path(path: &str, section: &'static str, reserved_geo: bool) -> Result<()> {
    let mut parts = Path::new(path)
        .components()
        .filter(|p| *p != Component::CurDir);
    let Some(Component::Normal(first)) = parts.next() else {
        return Err(
            ParseError::ProviderPath(section, "Expected a relative provider path".into()).into(),
        );
    };
    let first = first.to_string_lossy().to_lowercase();
    let reserved_app = matches!(
        first.as_str(),
        "ui" | "capture" | "cache.db" | "selector-cache.json"
    );
    let reserved_db = reserved_geo
        && matches!(
            first.as_str(),
            "geolite2-asn.mmdb"
                | "geoip.metadb"
                | "geoip.dat"
                | "geosite.dat"
                | "country.mmdb"
                | "asn.mmdb"
        );
    if reserved_app
        || reserved_db
        || first.starts_with('.')
        || !parts.all(|p| matches!(p, Component::Normal(_)))
    {
        return Err(
            ParseError::ProviderPath(section, "Reserved or invalid provider path".into()).into(),
        );
    }
    Ok(())
}

// Provider and geodata caches share Working with the UI and the recorder. In
// particular, an HTTP download must never overwrite a served web asset.
fn validate_provider_paths(raw: &RawConfig) -> Result<()> {
    for (name, provider) in raw.rule_providers.iter().flatten() {
        let path = provider
            .path
            .clone()
            .unwrap_or_else(|| default_rule_provider_path(name));
        validate_relative_path(&path, "rule-providers", true)?;
    }
    for (name, provider) in raw.proxy_providers.iter().flatten() {
        let path = provider
            .path
            .clone()
            .unwrap_or_else(|| default_proxy_provider_path(name));
        validate_relative_path(&path, "proxy-providers", true)?;
    }
    if let Some(geodata) = &raw.geodata {
        for path in [
            geodata.mmdb_path.as_deref(),
            geodata.asn_path.as_deref(),
            geodata.geosite_path.as_deref(),
        ]
        .into_iter()
        .flatten()
        {
            let path = path.trim();
            if !path.is_empty() {
                validate_relative_path(path, "geodata", false)?;
            }
        }
    }
    Ok(())
}

pub fn parse(yaml: &str, settings: &Settings, ios: bool) -> Result<(RawConfig, NetworkPlan)> {
    if yaml.trim().is_empty() || yaml.len() > 32 << 20 {
        return Err(ParseError::Yaml("Invalid YAML profile size".into()).into());
    }
    // Check mapping keys as well as RawConfig using the same YAML 1.2 +
    // merge-key parser. YAML null maps to None for optional fields, and must
    // not smuggle a reserved key directly or through <<: merge keys.
    #[derive(Deserialize)]
    #[serde(transparent)]
    struct Keys(std::collections::BTreeMap<String, serde::de::IgnoredAny>);
    let keys: Keys =
        read_yaml(yaml).map_err(|_| ParseError::Yaml("Expected one YAML mapping".into()))?;
    let reserved = [
        "mitm",
        "surge-mitm",
        "module",
        "script",
        "surge-modules",
        "modules",
        "ca-p12",
        "ca-passphrase",
    ];
    if let Some(key) = keys
        .0
        .keys()
        .find(|k| reserved.iter().any(|name| k.eq_ignore_ascii_case(name)))
    {
        return Err(ParseError::ReservedKey(key.clone()).into());
    }
    let mut raw =
        meow_config::parse_raw_yaml(yaml).map_err(|e| ParseError::Yaml(format!("{e:#}")))?;
    if let Some(key) = raw
        .extra
        .keys()
        .find(|k| reserved.iter().any(|name| k.eq_ignore_ascii_case(name)))
    {
        return Err(ParseError::ReservedKey(key.clone()).into());
    }
    if raw.mitm.is_some() {
        return Err(ParseError::ReservedKey("mitm".into()).into());
    }
    if raw.module.is_some() {
        return Err(ParseError::ReservedKey("module".into()).into());
    }
    if raw.script.is_some() {
        return Err(ParseError::ReservedKey("script".into()).into());
    }
    validate_provider_paths(&raw)?;
    let plan = network(&mut raw, settings, ios)?;
    // The NE owns system listeners and routing. A subscription must not
    // make the private administration channel reachable on another socket.
    raw.port = None;
    raw.socks_port = None;
    raw.tproxy_port = None;
    raw.redir_port = None;
    raw.mixed_port = None;
    raw.allow_lan = Some(false);
    raw.listeners = None;
    raw.routing_mark = None;
    raw.interface_name = None;
    for proxy in raw.proxies.iter_mut().flatten() {
        proxy.remove("interface-name");
        proxy.remove("routing-mark");
    }
    for provider in raw
        .proxy_providers
        .iter_mut()
        .flat_map(|providers| providers.values_mut())
    {
        for proxy in provider.payload.iter_mut().flatten() {
            proxy.remove("interface-name");
            proxy.remove("routing-mark");
        }
        if provider.provider_type == "inline" {
            if let Some(overrides) = &mut provider.override_ {
                overrides.remove("interface-name");
                overrides.remove("routing-mark");
            }
        } else {
            // Neutralize any interface-name/routing-mark present in remote or
            // cached provider payloads as well as explicit override blocks.
            let overrides = provider.override_.get_or_insert_default();
            overrides.insert("interface-name".into(), Value::String(String::new()));
            overrides.insert("routing-mark".into(), Value::from(0));
        }
    }
    // Keep this list aligned with `super::CONTROLLER_KEYS`.
    raw.external_controller = None;
    raw.external_controller_unix = None;
    raw.external_controller_tls = None;
    raw.external_controller_pipe = None;
    raw.external_controller_cors = None;
    raw.external_ui = None;
    raw.external_ui_name = None;
    raw.external_ui_url = None;
    raw.secret = None;
    raw.ntp = None;
    raw.geox_url = None;
    raw.geo_auto_update = Some(false);
    if let Some(geodata) = &mut raw.geodata {
        geodata.url = None;
        geodata.auto_update = Some(false);
    }
    raw.logbook = None;
    raw.traffic_ledger = None;
    if !raw.subscriptions.as_ref().is_none_or(Vec::is_empty) {
        return Err(ParseError::Subscriptions.into());
    }
    raw.strict = Some(true);
    raw.log_level = Some(LOG_LEVELS[usize::from(settings.log_level.min(4))].into());
    let profile = raw.profile.get_or_insert_default();
    profile.store_selected = Some(true);
    profile.store_fake_ip = Some(false);
    if raw.dns.is_none() {
        raw.dns = Some(serde_json::from_value(serde_json::json!({"enable":true}))?);
    }
    if let Some(dns) = &mut raw.dns {
        dns.enable = Some(true);
        dns.listen = None;
        dns.enhanced_mode = Some("redir-host".into());
        dns.store_fake_ip = Some(false);
        if dns.nameserver.is_none() {
            dns.nameserver = Some(vec!["1.1.1.1".into(), "8.8.8.8".into()]);
        }
    }
    if !settings.enable_auto_latency_test {
        for provider in raw
            .proxy_providers
            .iter_mut()
            .flat_map(|providers| providers.values_mut())
        {
            if let Some(check) = &mut provider.health_check {
                check.enable = Some(false);
            }
        }
        for group in raw.proxy_groups.iter_mut().flatten() {
            group.interval = Some(0);
            group.lazy = Some(true);
        }
    }
    Ok((raw, plan))
}

pub(crate) fn read_yaml<T: serde::de::DeserializeOwned + Send + 'static>(yaml: &str) -> Result<T> {
    let doc = meow_common::yaml::run_on_parse_stack(yaml, |text| {
        let opts = serde_saphyr::options! {
            with_snippet: false,
            strict_booleans: true,
            reject_unsupported_tags: true,
            ignore_binary_tag_for_string: true,
            non_finite_float_policy: serde_saphyr::NonFiniteFloatPolicy::PassThrough,
            budget: serde_saphyr::budget! { max_depth: meow_common::yaml::MAX_DEPTH },
        };
        serde_saphyr::from_str_with_options(text, opts)
    })??;
    Ok(doc)
}
