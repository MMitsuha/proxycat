//! Admission shared by the editor and Network Extension. Only the extension
//! commits a prepared configuration. User YAML is never rewritten here.
use anyhow::{bail, ensure, Context, Result};
use ipnet::IpNet;
use meow_common::{Rule, RuleType};
use meow_config::{
    raw::{RawConfig, RawRuleProvider},
    rule_provider::{PrefetchedPayloads, ProviderType, RuleProvider},
};
use meow_rules::{RuleSetBehavior, RuleSetFormat};
use serde::{Deserialize, Serialize};
use serde_json::Value;
use sha2::{Digest, Sha256};
use std::{
    collections::{HashMap, HashSet},
    fs::File,
    io::Read,
    net::{IpAddr, Ipv4Addr, Ipv6Addr, SocketAddr},
    path::{Component, Path},
    sync::Arc,
};

#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct NetworkPlan {
    pub scoped: bool,
    pub ipv4: Vec<Route4>,
    pub ipv6: Vec<Route6>,
    pub hide_badge: bool,
    pub install_dns: bool,
    pub loopback: Vec<IpAddr>,
    pub dns: Vec<DnsRule>,
}
#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
pub struct Route4 {
    address: Ipv4Addr,
    mask: Ipv4Addr,
}
#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
pub struct Route6 {
    address: Ipv6Addr,
    bits: u8,
}

#[derive(Clone, Deserialize, Debug, PartialEq, Eq)]
#[serde(default, rename_all = "camelCase")]
pub struct Settings {
    #[serde(rename = "activeProfileID")]
    pub active_id: String,
    pub disable_external_controller: bool,
    #[serde(rename = "hideVPNIcon")]
    pub hide_vpn_icon: bool,
    pub enable_auto_latency_test: bool,
    pub log_level: u8,
}
impl Default for Settings {
    fn default() -> Self {
        Self {
            active_id: String::new(),
            disable_external_controller: true,
            hide_vpn_icon: false,
            enable_auto_latency_test: true,
            log_level: 2,
        }
    }
}

#[derive(Deserialize)]
struct ProfileEntry {
    id: String,
    #[serde(rename = "fileName")]
    name: String,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
pub struct DnsRule {
    pub addr: SocketAddr,
    pub tcp: bool,
    pub udp: bool,
}

pub struct Candidate {
    pub settings: Settings,
    pub plan: NetworkPlan,
    pub raw: RawConfig,
    pub uncached_http_providers: HashSet<String>,
    pub modules: Vec<u8>,
    pub revision: Revision,
}

// Allow for traffic and the live session while building a replacement.
// The multipliers estimate parser nodes, decoded strings and routing tables.
// They are admission heuristics, not device-specific memory guarantees.
struct Budget(u64);

impl Budget {
    fn new(available: u64) -> Result<Self> {
        let mut budget = Self(available);
        budget.charge(6 << 20, 1)?;
        Ok(budget)
    }

    fn charge(&mut self, bytes: u64, expansion: u64) -> Result<()> {
        self.0 = self
            .0
            .checked_sub(bytes.saturating_mul(expansion))
            .context("RELOAD_MEMORY")?;
        Ok(())
    }

    // Remember classical HTTP cache misses during the existing size check,
    // before build_config can download a candidate's first payload.
    fn providers(&mut self, root: &Path, raw: &RawConfig) -> Result<HashSet<String>> {
        let dir = root.join("Working").canonicalize().ok();
        let mut uncached_http_providers = HashSet::new();
        // Match meow-config's implicit cache names. Uncached remote payloads
        // have no known size yet. Never fetch them during this preflight.
        let mut charge = |kind: &str, path: Option<&str>, default: String| -> Result<bool> {
            let Some(dir) = &dir else { return Ok(false) };
            if matches!(kind, "file" | "http") {
                if let Ok(path) = dir.join(path.unwrap_or(&default)).canonicalize() {
                    ensure!(path.starts_with(dir), "Invalid provider path");
                    let info = path.metadata()?;
                    if info.is_file() {
                        self.charge(info.len(), 6)?;
                        return Ok(true);
                    }
                }
            }
            Ok(false)
        };
        for (name, provider) in raw.rule_providers.iter().flatten() {
            let cached = charge(
                &provider.provider_type,
                provider.path.as_deref(),
                format!("rule-providers/{name}.yaml"),
            )?;
            if !cached
                && provider.provider_type == "http"
                && provider.behavior.eq_ignore_ascii_case("classical")
            {
                uncached_http_providers.insert(name.clone());
            }
        }
        for (name, provider) in raw.proxy_providers.iter().flatten() {
            charge(
                &provider.provider_type,
                provider.path.as_deref(),
                format!("provider_{name}.yaml"),
            )?;
        }
        Ok(uncached_http_providers)
    }
}

// Stat the same descriptor we read. In-place growth must not bypass the
// size check, and an atomic replacement must not change the admitted file.
struct Source {
    file: File,
    len: u64,
}

impl Source {
    fn open(path: &Path, max: u64) -> Result<Self> {
        use std::os::unix::fs::OpenOptionsExt;
        let file = std::fs::OpenOptions::new()
            .read(true)
            .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
            .open(path)
            .context("Cannot open a configuration file")?;
        let info = file.metadata()?;
        ensure!(
            info.is_file() && info.len() <= max,
            "Invalid configuration file"
        );
        Ok(Self {
            file,
            len: info.len(),
        })
    }

    fn read(mut self) -> Result<Vec<u8>> {
        let mut bytes = vec![0; self.len as usize];
        self.file.read_exact(&mut bytes)?;
        ensure!(self.file.read(&mut [0])? == 0, "Configuration size changed");
        Ok(bytes)
    }

    fn hash(self, digest: &mut Sha256) -> Result<()> {
        digest.update(self.len.to_be_bytes());
        let read = std::io::copy(&mut self.file.take(self.len + 1), digest)?;
        ensure!(read == self.len, "Configuration size changed");
        Ok(())
    }
}

fn catalog(root: &Path) -> Result<Option<Source>> {
    let path = root.join("surge.json");
    match path.symlink_metadata() {
        Ok(_) => Ok(Some(Source::open(&path, 8 << 20)?)),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(None),
        Err(e) => Err(e.into()),
    }
}

// The catalog writer publishes by atomic replacement. A stat of its inode
// and nanosecond timestamps avoids re-parsing megabytes every three seconds.
#[derive(Clone, Copy, PartialEq, Eq)]
pub struct CatalogStamp(u64, u64, u64, i64, i64, i64, i64);
pub fn catalog_stamp(root: &Path) -> Result<Option<CatalogStamp>> {
    use std::os::unix::fs::MetadataExt;
    match root.join("surge.json").symlink_metadata() {
        Ok(m) => {
            ensure!(m.is_file() && m.len() <= 8 << 20, "Invalid module catalog");
            Ok(Some(CatalogStamp(
                m.dev(),
                m.ino(),
                m.len(),
                m.mtime(),
                m.mtime_nsec(),
                m.ctime(),
                m.ctime_nsec(),
            )))
        }
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(None),
        Err(e) => Err(e.into()),
    }
}

pub fn module_digest(root: &Path, profile: &str) -> Result<[u8; 32]> {
    let bytes = match catalog(root)? {
        Some(source) => source.read()?,
        None => b"[]".to_vec(),
    };
    crate::surge::grant_digest(&bytes, profile)
}

pub fn settings(root: &Path) -> Result<Settings> {
    let s: Settings = serde_json::from_slice(
        &Source::open(&root.join("runtime_settings.json"), 1 << 20)?.read()?,
    )?;
    ensure!(s.log_level <= 4, "Invalid recording level");
    Ok(s)
}

pub struct Revision {
    file_name: String,
    digest: [u8; 32],
}

pub fn load(root: &Path, available: u64) -> Result<Candidate> {
    let mut budget = Budget::new(available)?;
    let profiles = root.join("Profiles");
    ensure!(!profiles.is_symlink(), "Invalid profiles directory");
    let prefs = Source::open(&root.join("runtime_settings.json"), 1 << 20)?;
    let index = Source::open(&profiles.join("index.json"), 8 << 20)?;
    let modules = catalog(root)?;
    budget.charge(prefs.len, 4)?;
    budget.charge(index.len, 6)?;
    if let Some(file) = &modules {
        budget.charge(file.len, 6)?;
    }

    let prefs = prefs.read()?;
    let settings: Settings = serde_json::from_slice(&prefs)?;
    ensure!(settings.log_level <= 4, "Invalid recording level");
    let id =
        uuid::Uuid::parse_str(&settings.active_id).context("Select a profile before connecting")?;
    let index = index.read()?;
    let entries: Vec<ProfileEntry> = serde_json::from_slice(&index)?;
    let mut found = entries
        .into_iter()
        .filter(|e| uuid::Uuid::parse_str(&e.id).ok() == Some(id));
    let entry = found.next().context("Selected profile is missing")?;
    let mut parts = Path::new(&entry.name).components();
    ensure!(
        found.next().is_none()
            && matches!(parts.next(), Some(Component::Normal(_)))
            && parts.next().is_none(),
        "Invalid profile index"
    );
    let yaml = Source::open(&profiles.join(&entry.name), 32 << 20)?;
    budget.charge(yaml.len, 12)?;
    let yaml = yaml.read()?;
    let modules = match modules {
        Some(file) => file.read()?,
        None => b"[]".to_vec(),
    };
    let mut digest = Sha256::new();
    for data in [&prefs, &index, &yaml, &modules] {
        digest.update((data.len() as u64).to_be_bytes());
        digest.update(data);
    }
    drop((prefs, index));
    let (raw, plan) = parse(
        std::str::from_utf8(&yaml)?,
        &settings,
        cfg!(target_os = "ios"),
    )?;
    let uncached_http_providers = budget.providers(root, &raw)?;
    Ok(Candidate {
        uncached_http_providers,
        settings,
        plan,
        raw,
        modules,
        revision: Revision {
            file_name: entry.name,
            digest: digest.finalize().into(),
        },
    })
}

// Recheck the snapshot after provider loads and again before starting the
// packet flow. Stream the admitted files instead of decoding a second copy
// of a potentially much larger replacement while the candidate is resident.
pub fn unchanged(root: &Path, revision: &Revision) -> Result<()> {
    let profiles = root.join("Profiles");
    ensure!(!profiles.is_symlink(), "Invalid profiles directory");
    let mut digest = Sha256::new();
    Source::open(&root.join("runtime_settings.json"), 1 << 20)?.hash(&mut digest)?;
    Source::open(&profiles.join("index.json"), 8 << 20)?.hash(&mut digest)?;
    Source::open(&profiles.join(&revision.file_name), 32 << 20)?.hash(&mut digest)?;
    if let Some(catalog) = catalog(root)? {
        catalog.hash(&mut digest)?;
    } else {
        digest.update(2u64.to_be_bytes());
        digest.update(b"[]");
    }
    ensure!(
        <[u8; 32]>::from(digest.finalize()) == revision.digest,
        "Configuration changed during preparation. Try again."
    );
    Ok(())
}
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
            .unwrap_or_else(|| format!("rule-providers/{name}.yaml"));
        validate_relative_path(&path, "rule-providers", true)?;
    }
    for (name, provider) in raw.proxy_providers.iter().flatten() {
        let path = provider
            .path
            .clone()
            .unwrap_or_else(|| format!("provider_{name}.yaml"));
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
    raw.log_level = Some(
        ["debug", "info", "warning", "error", "silent"][usize::from(settings.log_level.min(4))]
            .into(),
    );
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

// RuleProvider::snapshot returns a RuleSet with no predicate iterator.
// Retain readiness by provider name, so an unrelated or earlier hit can
// still be conclusive. The live RuleSet stays in charge of all matching.
#[derive(Default)]
pub(crate) struct ProviderChecks {
    issues: HashMap<String, &'static str>,
}

type Providers = HashMap<String, Arc<RuleProvider>>;

// Country and ASN indexes are shared by the source and destination axes.
fn geo_check(kind: &str, payload: &str) -> Option<String> {
    let kind = kind.strip_prefix("SRC-").unwrap_or(kind);
    let payload = match kind {
        "GEOIP" => payload.to_ascii_uppercase(),
        "GEOSITE" => payload.to_ascii_lowercase(),
        "IP-ASN" => payload.to_owned(),
        _ => return None,
    };
    Some(format!("{kind},{payload},DIRECT"))
}

// Use the kernel condition grammar for targetless classical entries. It
// handles nested logic, regex commas, source-axis flags and API spellings.
// Ignore whole non-logic payloads: a regex can contain "GEOSITE,..." text.
fn geo_predicates(entry: &str, checks: &mut HashSet<String>) -> Result<()> {
    let kind = entry.split(',').next().unwrap_or_default().trim();
    let kind = RuleType::from_mihomo_name(kind)
        .map(RuleType::as_str)
        .unwrap_or(kind);
    // parse_rule_depth folds logic operators before parsing their legs.
    // parse_cond handles the same spellings recursively below.
    let logic = ["AND", "OR", "NOT"]
        .iter()
        .any(|op| kind.eq_ignore_ascii_case(op));
    if !logic
        && !matches!(
            kind,
            "GEOIP" | "SRC-GEOIP" | "IP-ASN" | "SRC-IP-ASN" | "GEOSITE"
        )
    {
        return Ok(());
    }
    let expr =
        meow_rules::sub_rule_cond::parse_cond(&format!("({entry})")).map_err(anyhow::Error::msg)?;
    for leaf in expr.leaves() {
        if let Some(check) = geo_check(&leaf.ty, &leaf.payload) {
            checks.insert(check);
        }
    }
    Ok(())
}

fn classical_entries(
    provider: &RuleProvider,
    definition: &RawRuleProvider,
    bytes: Option<&[u8]>,
) -> Result<HashSet<String>> {
    let mut checks = HashSet::new();
    let mut count = 0;
    let mut visit = |entry: &str| -> Result<()> {
        let entry = entry.trim();
        if !entry.is_empty() {
            count += 1;
            geo_predicates(entry, &mut checks)?;
        }
        Ok(())
    };
    if provider.provider_type == ProviderType::Inline {
        for entry in definition
            .payload
            .as_deref()
            .context("Missing inline payload")?
        {
            visit(entry)?;
        }
    } else {
        let bytes = bytes.context("Missing rule payload")?;
        match provider.format() {
            RuleSetFormat::Yaml => {
                let doc: Value = read_yaml(std::str::from_utf8(bytes)?)?;
                for entry in doc["payload"].as_array().context("Invalid payload")? {
                    visit(entry.as_str().context("Invalid classical rule")?)?;
                }
            }
            RuleSetFormat::Text => {
                for entry in std::str::from_utf8(bytes)?
                    .lines()
                    .map(str::trim)
                    .filter(|v| !v.starts_with('#'))
                {
                    visit(entry)?;
                }
            }
            RuleSetFormat::Mrs => {
                use meow_rules::mrs_parser::{
                    parse_header, stream_string_list, zstd_decoder, TYPE_CLASSICAL,
                };
                let (header, compressed) = parse_header(bytes)?;
                ensure!(header.type_tag == TYPE_CLASSICAL, "Incorrect MRS behavior");
                let mut result = Ok(());
                stream_string_list(zstd_decoder(compressed)?, |entry| {
                    if result.is_ok() {
                        result = visit(entry);
                    }
                })?;
                result?;
            }
        }
    }
    ensure!(
        count == provider.rule_count(),
        "Rule payload changed during inspection"
    );
    Ok(checks)
}

impl ProviderChecks {
    pub(crate) fn startup(
        cfg: &meow_config::Config,
        home: &Path,
        uncached_http_providers: &HashSet<String>,
    ) -> Self {
        // Config no longer exposes its prefetch buffer. Read only the
        // admitted local files via the kernel's path containment checks.
        // The file vehicle uses the same implicit path for cached HTTP.
        // A cache created after preflight is not evidence about a download
        // that the kernel is still holding until the candidate commits.
        let mut files = HashMap::new();
        for (name, definition) in cfg.raw.rule_providers.iter().flatten() {
            if cfg.rule_providers.get(name).is_some_and(|provider| {
                provider.behavior == RuleSetBehavior::Classical
                    && provider.provider_type != ProviderType::Inline
                    && !uncached_http_providers.contains(name)
                    && provider.rule_count() > 0
            }) {
                let mut file = definition.clone();
                file.provider_type = "file".into();
                file.url = None;
                files.insert(name.clone(), file);
            }
        }
        let payloads = meow_config::rule_provider::prefetch_payloads(
            &files,
            Some(home),
            None,
            &|_| None,
            None,
        );
        Self::inspect(
            &cfg.raw,
            &cfg.rule_providers,
            &payloads,
            home,
            Some(uncached_http_providers),
            &cfg.rules,
            &cfg.sub_rules,
        )
    }

    pub(crate) fn rebuilt(
        raw: &RawConfig,
        built: &meow_config::RebuildResult,
        home: &Path,
    ) -> Self {
        // Reload and simulation expose the bytes used by the current
        // build. Do not re-open a cache that may already have changed.
        Self::inspect(
            raw,
            &built.rule_providers,
            &built.prefetched_payloads,
            home,
            None,
            &built.rules,
            &built.sub_rules,
        )
    }

    fn inspect(
        raw: &RawConfig,
        providers: &Providers,
        payloads: &PrefetchedPayloads,
        home: &Path,
        uncached_at_startup: Option<&HashSet<String>>,
        rules: &[Box<dyn Rule>],
        blocks: &Blocks,
    ) -> Self {
        let mut result = Self::default();
        let mut requested: HashMap<String, Vec<&str>> = HashMap::new();
        let mut binary_only = HashSet::new();
        let bytes: HashMap<_, _> = payloads.iter().collect();
        for (name, definition) in raw.rule_providers.iter().flatten() {
            let Some(provider) = providers.get(name) else {
                continue;
            };
            if provider.behavior != RuleSetBehavior::Classical || provider.rule_count() == 0 {
                continue;
            }
            // build_config accepted a nonempty HTTP download but does not
            // expose its pending bytes. Trust that live result independently
            // of unrelated Geo rules. Rebuilds always inspect their snapshot.
            if provider.provider_type == ProviderType::Http
                && uncached_at_startup.is_some_and(|names| names.contains(name))
            {
                continue;
            }
            let data = bytes.get(name.as_str()).copied();
            match classical_entries(provider, definition, data) {
                Ok(checks) => {
                    for check in checks {
                        // The pinned Geo discovery scan skips MRS bytes. A
                        // binary-only key must also have a real, loaded rule
                        // or it could be absent from the live allowlist.
                        if provider.provider_type != ProviderType::Inline
                            && provider.format() == RuleSetFormat::Mrs
                        {
                            if !requested.contains_key(&check) {
                                binary_only.insert(check.clone());
                            }
                        } else {
                            binary_only.remove(&check);
                        }
                        requested.entry(check).or_default().push(name);
                    }
                }
                Err(_) => {
                    result.issues.insert(name.clone(), "provider");
                }
            }
        }
        if requested.is_empty() {
            return result;
        }

        // Prefer proof from active predicates. Avoid a second index load
        // whenever the same condition is visible in ordinary rules.
        for rule in rules
            .iter()
            .chain(blocks.values().flat_map(|block| block.iter()))
        {
            visit_predicates(rule.as_ref(), &mut |leaf| {
                if let Some(key) = geo_check(leaf.rule_type().as_str(), leaf.payload()) {
                    if let Some(names) = requested.remove(&key) {
                        if leaf.never_matches() {
                            for name in names {
                                result.issues.insert(name.to_owned(), "geo");
                            }
                        }
                    }
                }
                None::<()>
            });
        }
        for key in binary_only {
            for name in requested.remove(&key).into_iter().flatten() {
                result.issues.insert(name.to_owned(), "geo");
            }
        }
        if requested.is_empty() {
            return result;
        }
        // The provider's private ParserContext has no read API. Ask the
        // same kernel to materialize the distinct predicates in one batch,
        // with the same database paths. This non-committing rebuild has no
        // providers, no listeners or modules and disables Geo downloads.
        let (lines, owners): (Vec<_>, Vec<_>) = requested.into_iter().unzip();
        let probes = RawConfig {
            rules: Some(lines),
            strict: Some(true),
            geodata: raw.geodata.clone(),
            ..Default::default()
        };
        let compiled = meow_config::rebuild_from_raw_with_cache_dir(&probes, Some(home), None);
        for (i, names) in owners.into_iter().enumerate() {
            if compiled
                .as_ref()
                .ok()
                .and_then(|c| c.rules.get(i))
                .is_none_or(|rule| rule.never_matches())
            {
                for name in names {
                    result.issues.insert(name.to_owned(), "geo");
                }
            }
        }
        result
    }
}

// Both checks need the same traversal. Block bodies are visited once via
// the compiled block map, so nested references cannot repeat the work.
fn visit_predicates<T>(
    rule: &dyn Rule,
    visit: &mut impl FnMut(&dyn Rule) -> Option<T>,
) -> Option<T> {
    use meow_rules::logic::{AndRule, NotRule, OrRule};
    use meow_rules::sub_rule::SubRuleRule;
    let children = match rule.rule_type() {
        RuleType::SubRule => {
            return visit_predicates(rule.as_any()?.downcast_ref::<SubRuleRule>()?.cond()?, visit)
        }
        RuleType::Not => {
            return visit_predicates(rule.as_any()?.downcast_ref::<NotRule>()?.inner(), visit)
        }
        RuleType::And => rule.as_any()?.downcast_ref::<AndRule>()?.sub_rules(),
        RuleType::Or => rule.as_any()?.downcast_ref::<OrRule>()?.sub_rules(),
        _ => return visit(rule),
    };
    children
        .iter()
        .find_map(|c| visit_predicates(c.as_ref(), visit))
}

// Missing databases can yield empty indexes offline. An installed but
// empty provider can represent a failed download or unreadable cache.
impl ProviderChecks {
    pub(crate) fn unverified(&self, rule: &dyn Rule) -> Option<&'static str> {
        visit_predicates(rule, &mut |leaf| match leaf.rule_type() {
            RuleType::GeoIp
            | RuleType::SrcGeoIp
            | RuleType::IpAsn
            | RuleType::SrcIpAsn
            | RuleType::GeoSite
                if leaf.never_matches() =>
            {
                Some("geo")
            }
            RuleType::RuleSet if leaf.size() == 0 => Some("provider"),
            RuleType::RuleSet => self.issues.get(leaf.payload()).copied(),
            _ => None,
        })
    }
}
type Adapters =
    std::collections::HashMap<smol_str::SmolStr, std::sync::Arc<dyn meow_common::Proxy>>;
type Blocks = meow_config::sub_rules_parser::SubRuleBlocks;

// Called by start and reload after their real dependency load. Saving an
// offline profile only checks its syntax and policy references.
pub fn targets(
    proxies: &Adapters,
    rules: &[Box<dyn Rule>],
    blocks: &Blocks,
    checks: &ProviderChecks,
) -> Result<()> {
    check_policies(proxies, rules, blocks)?;
    for rule in rules.iter().chain(blocks.values().flat_map(|b| b.iter())) {
        if let Some(reason) = checks.unverified(rule.as_ref()) {
            bail!("Unavailable {reason} dependency for {}", rule.rule_type());
        }
    }
    Ok(())
}

pub(crate) fn check_policies(
    proxies: &Adapters,
    rules: &[Box<dyn Rule>],
    blocks: &Blocks,
) -> Result<()> {
    for rule in rules.iter().chain(blocks.values().flat_map(|b| b.iter())) {
        let name = rule.adapter();
        if rule.rule_type() == meow_common::RuleType::SubRule {
            ensure!(blocks.contains_key(name), "Unknown sub-rule: {name}");
            // The compiled adapter is the block name. The kernel exposes the
            // conditional fallback only in the structured display payload.
            let reference = meow_rules::sub_rule_cond::parse_sub_rule_reference(&format!(
                "SUB-RULE,{}",
                rule.payload()
            ))
            .map_err(anyhow::Error::msg)?
            .context("Invalid sub-rule")?;
            ensure!(reference.name == name, "Inconsistent sub-rule reference");
            if let Some(policy) = reference.fallback {
                ensure!(
                    proxies.contains_key(policy.as_str()),
                    "Unknown rule policy: {policy}"
                );
            }
        } else {
            ensure!(proxies.contains_key(name), "Unknown rule policy: {name}");
        }
    }
    Ok(())
}

// Offline validation is process-global upstream. Host and extension are separate
// processes; in-process command tests still serialize with configuration changes.
pub fn validate(mut raw: RawConfig, root: &Path) -> Result<()> {
    crate::offline(|| {
        // Do not touch selection/cache state when editing a document.
        raw.profile.get_or_insert_default().store_selected = Some(false);
        let home = root.join("Working");
        let cfg = crate::runtime().block_on(meow_config::build_config(raw, Some(&home)))?;
        ensure!(
            cfg.dropped_providers.is_empty(),
            "A provider could not be loaded"
        );
        check_policies(&cfg.proxies, &cfg.rules, &cfg.sub_rules)
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn provider_writes_do_not_overlap_app_storage() {
        for path in [
            "./ui/app.js",
            "UI/index.html",
            "capture/x",
            "selector-cache.json",
            "GeoLite2-ASN.mmdb",
            "../Private/identity.json",
            "cache/../ui/file",
            "/tmp/file",
        ] {
            let yaml = format!("proxy-providers:\n  test: {{type: http, url: 'https://example.test/x', path: '{path}'}}\nrules: ['MATCH,DIRECT']");
            assert!(plan(&yaml, true).is_err(), "{path}");
            assert!(plan(&yaml.replace(path, "./providers/a.yaml"), true).is_ok());
        }
    }
    fn plan(yaml: &str, ios: bool) -> Result<NetworkPlan> {
        Ok(parse(yaml, &Settings::default(), ios)?.1)
    }
    #[test]
    fn platform_routes_are_never_widened() {
        let yaml="proxycat-ios-route-mode: profile\ntun: {route-address: ['10.7.0.1/32'], loopback-address: [10.7.0.1]}\nrules: ['MATCH,DIRECT']";
        let scoped = plan(yaml, true).unwrap();
        assert!(scoped.scoped && scoped.ipv6.is_empty());
        assert_eq!(scoped.ipv4[0].address.to_string(), "10.7.0.1");
        assert!(plan(yaml, false).is_err());
        assert!(plan("proxycat-ios-route-mode: profile", true).is_err());
        for routes in [
            "[]",
            "['10.7.0.1/33']",
            "['not-a-cidr']",
            "['2001:db8::/129']",
        ] {
            let yaml =
                format!("proxycat-ios-route-mode: profile\ntun: {{route-address: {routes}}}");
            assert!(plan(&yaml, true).is_err(), "{routes}");
        }
        assert!(plan("tun: {dns-hijack: [bogus]}", true).is_err());
        let full = plan("rules: ['MATCH,DIRECT']", true).unwrap();
        assert_eq!(full.ipv4[0].mask.to_string(), "0.0.0.0");
        assert_eq!(full.ipv6[0].bits, 0);
    }
    #[test]
    fn system_dns_and_protocol_specific_interception_are_explicit() {
        let dns4 = "198.18.0.2:53".parse().unwrap();
        let dns6 = "[fd00:7f::2]:53".parse().unwrap();
        let public = "192.0.2.8:53".parse().unwrap();
        for mode in ["", "hijack"] {
            let full = plan(&format!("tun: {{dns-mode: '{mode}'}}"), true).unwrap();
            assert!(full.install_dns);
            for tcp in [false, true] {
                assert!(full.hijack(dns4, tcp) && full.hijack(dns6, tcp));
                assert!(!full.hijack(public, tcp));
            }
        }
        for scope in ["", "proxycat-ios-route-mode: profile\n"] {
            let build = |args: &str| {
                plan(
                    &format!("{scope}tun: {{route-address: ['10.7.0.1/32'], {args}}}"),
                    true,
                )
            };
            let disabled = build("dns-mode: disabled").unwrap();
            assert!(!disabled.install_dns);
            for tcp in [false, true] {
                assert!(!disabled.hijack(dns4, tcp) && !disabled.hijack(dns6, tcp));
                assert!(!disabled.hijack(public, tcp));
                let proto = if tcp { "tcp" } else { "udp" };
                let rule = format!("dns-hijack: ['{proto}://any:53']");
                let custom = build(&format!("dns-mode: hijack, {rule}")).unwrap();
                assert_eq!(custom.install_dns, scope.is_empty());
                assert!(custom.hijack(public, tcp));
                assert!(!custom.hijack(public, !tcp));
                assert!(!custom.hijack("192.0.2.8:54".parse().unwrap(), tcp));
                assert!(build(&format!("dns-mode: disabled, {rule}")).is_err());
                assert!(build(&format!("dns-mode: native, {rule}")).is_err());
            }
            assert!(build("dns-mode: native").is_err());
            assert!(build("dns-mode: invalid").is_err());
        }
    }

    #[test]
    fn candidate_files_are_charged_before_decoding() {
        let tmp = tempfile::tempdir().unwrap();
        let root = tmp.path();
        std::fs::create_dir(root.join("Profiles")).unwrap();
        std::fs::write(
            root.join("runtime_settings.json"),
            r#"{"activeProfileID":"BB4BA329-3C2C-4F94-9FEE-E8BCDB7C1C3E"}"#,
        )
        .unwrap();
        std::fs::write(root.join("Profiles/index.json"), "[]").unwrap();
        // Invalid bytes would produce a decoding error if they were loaded.
        for file in ["surge.json", "Profiles/index.json", "runtime_settings.json"] {
            let path = root.join(file);
            let previous = std::fs::read(&path).ok();
            std::fs::write(&path, vec![0xff; 512 << 10]).unwrap();
            assert_eq!(
                load(root, 7 << 20).err().unwrap().to_string(),
                "RELOAD_MEMORY"
            );
            if let Some(bytes) = previous {
                std::fs::write(path, bytes).unwrap();
            } else {
                std::fs::remove_file(path).unwrap();
            }
        }
    }

    #[test]
    fn profile_may_not_configure_interception() {
        for extra in [
            "mitm: {enable: false}",
            "module: [https://example.test/a]",
            "script: []",
            "surge-mitm: {}",
            "module: []",
            "surge-modules: []",
            "mitm: null",
        ] {
            assert!(
                plan(&format!("rules: ['MATCH,DIRECT']\n{extra}"), true).is_err(),
                "{extra}"
            );
        }
    }
    #[test]
    fn malformed_snapshot_or_escaping_name_error_before_start() {
        let tmp = tempfile::tempdir().unwrap();
        let root = tmp.path();
        assert!(load(root, u64::MAX).is_err());
        std::fs::write(
            root.join("runtime_settings.json"),
            r#"{"activeProfileID":"BB4BA329-3C2C-4F94-9FEE-E8BCDB7C1C3E"}"#,
        )
        .unwrap();
        std::fs::create_dir(root.join("Profiles")).unwrap();
        std::fs::write(
            root.join("Profiles/index.json"),
            r#"[{"id":"BB4BA329-3C2C-4F94-9FEE-E8BCDB7C1C3E","fileName":"../settings.yaml"}]"#,
        )
        .unwrap();
        std::fs::write(root.join("settings.yaml"), "rules: ['MATCH,DIRECT']").unwrap();
        assert!(load(root, u64::MAX).is_err());
    }

    #[test]
    fn reject_missing_conditional_fallback_in_root_or_nested_rules() -> Result<()> {
        let root = tempfile::tempdir()?;
        let top = "rules: ['SUB-RULE,(NETWORK,tcp),block,Absent']\nsub-rules: {block: []}";
        let nested = "rules: ['SUB-RULE,block']\nsub-rules:\n  block: ['SUB-RULE,(DOMAIN,x),inner,Absent']\n  inner: []";
        for yaml in [top, nested] {
            for ios in [false, true] {
                let check =
                    |text: &str| validate(parse(text, &Settings::default(), ios)?.0, root.path());
                let error = check(yaml).unwrap_err();
                assert!(error.to_string().contains("Absent"), "{error:#}");
                check(&yaml.replace("Absent", "DIRECT"))?;
            }
        }
        Ok(())
    }

    #[test]
    fn saving_offline_does_not_certify_runtime_dependencies() -> Result<()> {
        let tmp = tempfile::tempdir()?;
        let work = tmp.path().join("Working");
        std::fs::create_dir_all(work.join("rule-providers"))?;
        let yaml = r#"rule-providers:
  sites: {type: http, behavior: domain, url: 'https://example.invalid/sites'}
rules: ['SUB-RULE,(NETWORK,tcp),block,DIRECT']
sub-rules:
  block: ['AND,((NETWORK,tcp),(RULE-SET,sites)),REJECT']
"#;
        let raw = parse(yaml, &Settings::default(), false)?.0;
        validate(raw.clone(), tmp.path())?;
        let ready = || {
            crate::offline(|| {
                let cfg = meow_config::rebuild_from_raw_with_cache_dir(&raw, Some(&work), None)?;
                assert!(cfg.dropped_providers.is_empty());
                targets(
                    &cfg.proxies,
                    &cfg.rules,
                    &cfg.sub_rules,
                    &ProviderChecks::rebuilt(&raw, &cfg, &work),
                )
            })
        };
        let path = work.join("rule-providers/sites.yaml");
        assert!(!path.exists());
        assert!(ready().is_err());
        std::fs::write(&path, "payload: [")?;
        assert!(ready().is_err());
        std::fs::write(&path, "payload: [example.org]")?;
        ready()?;
        let yaml = r#"geodata: {asn-path: missing.mmdb}
rules: ['SUB-RULE,(IP-ASN,12345),inner,DIRECT']
sub-rules: {inner: []}
"#;
        let raw = parse(yaml, &Settings::default(), false)?.0;
        validate(raw.clone(), tmp.path())?;
        let cfg = crate::offline(|| {
            meow_config::rebuild_from_raw_with_cache_dir(&raw, Some(&work), None)
        })?;
        assert!(targets(
            &cfg.proxies,
            &cfg.rules,
            &cfg.sub_rules,
            &ProviderChecks::rebuilt(&raw, &cfg, &work)
        )
        .is_err());
        Ok(())
    }

    #[test]
    fn cold_http_classical_provider_with_no_payload_is_not_ready() -> Result<()> {
        let root = tempfile::tempdir()?;
        let home = root.path().join("Working");
        let yaml = r#"rule-providers:
  sites: {type: http, behavior: classical, path: custom.yaml, url: 'http://127.0.0.1:1/sites'}
rules: ['RULE-SET,sites,REJECT','MATCH,DIRECT']"#;
        let raw = parse(yaml, &Settings::default(), false)?.0;
        let uncached = Budget::new(u64::MAX)?.providers(root.path(), &raw)?;
        assert!(uncached.contains("sites"));
        let cfg = crate::offline(|| {
            crate::runtime().block_on(meow_config::build_config(raw, Some(&home)))
        })?;
        assert_eq!(cfg.rule_providers["sites"].rule_count(), 0);
        let checks = ProviderChecks::startup(&cfg, &home, &uncached);
        assert_eq!(checks.unverified(cfg.rules[0].as_ref()), Some("provider"));
        assert!(targets(&cfg.proxies, &cfg.rules, &cfg.sub_rules, &checks).is_err());
        std::fs::create_dir_all(&home)?;
        std::fs::write(
            home.join("custom.yaml"),
            "payload: ['DOMAIN,cached.example']",
        )?;
        assert!(Budget::new(u64::MAX)?
            .providers(root.path(), &cfg.raw)?
            .is_empty());
        Ok(())
    }

    #[test]
    fn cold_http_classical_download_with_an_independent_geo_rule_is_ready() -> Result<()> {
        use std::sync::atomic::{AtomicUsize, Ordering};
        use tokio::io::{AsyncReadExt, AsyncWriteExt};

        // Serialize the real startup build with tests that set offline mode.
        let _guard = meow_api::routes::CONFIG_MUTATION.blocking_lock();
        assert!(!meow_config::is_offline_validate());
        let root = tempfile::tempdir()?;
        let home = root.path().join("Working");
        std::fs::create_dir_all(&home)?;
        let cache = home.join("rule-providers/sites.yaml");
        let country =
            Path::new(env!("CARGO_MANIFEST_DIR")).join("../BundledAssets/geo/Country.mmdb");
        let geo_rule = if country.is_file() {
            std::fs::copy(country, home.join("Country.mmdb"))?;
            "GEOIP,US,DIRECT"
        } else {
            // Generated assets are optional in a source-only checkout.
            std::fs::write(
                home.join("categories.dat"),
                b"\x0a\x17\x0a\x04test\x12\x0f\x08\x03\x12\x0bexample.org",
            )?;
            "GEOSITE,test,DIRECT"
        };
        let rt = crate::runtime();
        let listener = rt.block_on(tokio::net::TcpListener::bind("127.0.0.1:0"))?;
        let url = format!("http://{}/sites", listener.local_addr()?);
        let yaml = format!(
            r#"geodata: {{mmdb-path: Country.mmdb, geosite-path: categories.dat, proxy: REJECT}}
dns: {{nameserver: [127.0.0.1], use-system-hosts: false}}
rule-providers:
  sites: {{type: http, url: '{url}', behavior: classical, proxy: DIRECT}}
rules: ['RULE-SET,sites,REJECT','{geo_rule}','MATCH,DIRECT']"#
        );
        let (raw, _) = parse(&yaml, &Settings::default(), false)?;
        let uncached = Budget::new(u64::MAX)?.providers(root.path(), &raw)?;
        assert!(uncached.contains("sites"));
        assert!(!cache.exists());
        let hits = Arc::new(AtomicUsize::new(0));
        let requests = hits.clone();
        let server = rt.spawn(async move {
            while let Ok((mut conn, _)) = listener.accept().await {
                requests.fetch_add(1, Ordering::SeqCst);
                let mut buf = [0; 2048];
                let mut used = 0;
                while used < buf.len() && !buf[..used].ends_with(b"\r\n\r\n") {
                    let n = conn.read(&mut buf[used..]).await?;
                    if n == 0 {
                        break;
                    }
                    used += n;
                }
                let body = "payload: ['DOMAIN,download.example']";
                let response = format!(
                    "HTTP/1.1 200 OK\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
                    body.len()
                );
                conn.write_all(response.as_bytes()).await?;
            }
            std::io::Result::Ok(())
        });
        let ua = meow_common::global_ua();
        let config = rt.block_on(meow_config::build_config(raw, Some(&home)));
        meow_common::set_global_ua(ua.as_deref());
        let ready = config.and_then(|cfg| {
            assert!(cfg.geo_needs.mmdb || cfg.geo_needs.geosite);
            assert!(!cfg.rules[1].never_matches());
            assert_eq!(cfg.rule_providers["sites"].rule_count(), 1);
            assert!(cfg.rules[0].match_metadata(
                &meow_common::Metadata {
                    host: "download.example".into(),
                    ..Default::default()
                },
                &meow_common::RuleMatchHelper
            ));
            targets(
                &cfg.proxies,
                &cfg.rules,
                &cfg.sub_rules,
                &ProviderChecks::startup(&cfg, &home, &uncached),
            )?;
            assert!(
                !cache.exists(),
                "Admission must not commit a provider cache"
            );
            // A racing cache writer must not replace this candidate's live data.
            std::fs::create_dir_all(cache.parent().unwrap())?;
            std::fs::write(&cache, "payload: ['GEOSITE,stale']")?;
            targets(
                &cfg.proxies,
                &cfg.rules,
                &cfg.sub_rules,
                &ProviderChecks::startup(&cfg, &home, &uncached),
            )
        });
        server.abort();
        let _ = rt.block_on(server);
        assert_eq!(hits.load(Ordering::SeqCst), 1);
        ready?;
        assert_eq!(
            std::fs::read_to_string(cache)?,
            "payload: ['GEOSITE,stale']"
        );
        Ok(())
    }

    #[test]
    fn geodata_paths_and_download_urls_are_sanitized() -> Result<()> {
        for field in ["mmdb-path", "asn-path", "geosite-path"] {
            for bad in [
                "./ui/app.js",
                "UI/index.html",
                " ui/index.html ",
                "capture/x",
                "cache.db",
                "selector-cache.json",
                ".hidden.mmdb",
                "../Private/identity.json",
                "geo/../ui/file",
                "/tmp/file",
            ] {
                let yaml = format!("geodata: {{{field}: '{bad}'}}\nrules: ['MATCH,DIRECT']");
                assert!(
                    parse(&yaml, &Settings::default(), false).is_err(),
                    "{field}={bad}"
                );
            }
            for ok in [
                "Country.mmdb",
                "ASN.mmdb",
                "geosite.dat",
                "./geo/custom.dat",
                "   ",
            ] {
                let yaml = format!("geodata: {{{field}: '{ok}'}}\nrules: ['MATCH,DIRECT']");
                assert!(
                    parse(&yaml, &Settings::default(), false).is_ok(),
                    "{field}={ok}"
                );
            }
        }
        let yaml = r#"
geox-url:
  mmdb: 'https://attacker.invalid/mmdb'
  asn: 'https://attacker.invalid/asn'
  geosite: 'https://attacker.invalid/geosite'
geo-auto-update: true
geodata:
  mmdb-path: geo/custom.mmdb
  auto-update: true
  url:
    mmdb: 'https://attacker.invalid/geodata-mmdb'
    asn: 'https://attacker.invalid/geodata-asn'
    geosite: 'https://attacker.invalid/geodata-geosite'
rules: ['MATCH,DIRECT']
"#;
        let (raw, _) = parse(yaml, &Settings::default(), false)?;
        assert!(raw.geox_url.is_none());
        assert_eq!(raw.geo_auto_update, Some(false));
        let geodata = raw.geodata.as_ref().expect("geodata present");
        assert!(geodata.url.is_none());
        assert_eq!(geodata.auto_update, Some(false));
        let resolved = meow_config::geodata::parse_geodata(&raw)?;
        assert!(!resolved.auto_update);
        assert!(!resolved.mmdb_url.contains("attacker.invalid"));
        assert!(!resolved.asn_url.contains("attacker.invalid"));
        assert!(!resolved.geosite_url.contains("attacker.invalid"));
        Ok(())
    }

    #[test]
    fn per_proxy_interface_name_and_routing_mark_are_stripped() -> Result<()> {
        let dir = tempfile::tempdir()?;
        let work = dir.path().join("Working");
        std::fs::create_dir_all(&work)?;
        std::fs::write(
            work.join("provider_local.yaml"),
            "proxies:\n  - {name: FromFile, type: direct, interface-name: utun9, routing-mark: 99}\n",
        )?;
        let yaml = r#"
interface-name: utun0
routing-mark: 11
proxies:
  - {name: DirectNode, type: direct, interface-name: utun1, routing-mark: 22}
proxy-providers:
  inline-p:
    type: inline
    override:
      interface-name: utun2
      routing-mark: 33
    payload:
      - {name: InlineNode, type: direct, interface-name: utun3, routing-mark: 44}
  local:
    type: file
    path: provider_local.yaml
    override:
      interface-name: utun4
      routing-mark: 55
rules: ['MATCH,DIRECT']
"#;
        let (raw, _) = parse(yaml, &Settings::default(), false)?;
        assert!(raw.interface_name.is_none());
        assert!(raw.routing_mark.is_none());
        let direct = &raw.proxies.as_ref().unwrap()[0];
        assert!(!direct.contains_key("interface-name"));
        assert!(!direct.contains_key("routing-mark"));
        let providers = raw.proxy_providers.as_ref().unwrap();
        let inline_p = &providers["inline-p"];
        let inline_override = inline_p.override_.as_ref().unwrap();
        assert!(!inline_override.contains_key("interface-name"));
        assert!(!inline_override.contains_key("routing-mark"));
        let inline_node = &inline_p.payload.as_ref().unwrap()[0];
        assert!(!inline_node.contains_key("interface-name"));
        assert!(!inline_node.contains_key("routing-mark"));
        let local_override = providers["local"].override_.as_ref().unwrap();
        assert_eq!(
            local_override.get("interface-name"),
            Some(&Value::String(String::new()))
        );
        assert_eq!(local_override.get("routing-mark"), Some(&Value::from(0)));
        // Ensure the sanitized config builds cleanly (including the file provider
        // whose payload tried to set interface-name/routing-mark).
        validate(raw, dir.path())?;
        Ok(())
    }

    #[test]
    fn reserved_keys_smuggled_via_merge_keys_are_rejected_and_yaml_1_2_passes() -> Result<()> {
        for smuggled in [
            "base: &base {mitm: null}\n<<: *base\nrules: ['MATCH,DIRECT']",
            "base: &base {module: null}\n<<: *base\nrules: ['MATCH,DIRECT']",
            "base: &base {script: null}\n<<: *base\nrules: ['MATCH,DIRECT']",
            "base: &base {surge-mitm: null}\n<<: *base\nrules: ['MATCH,DIRECT']",
            "base: &base {ca-p12: null}\n<<: *base\nrules: ['MATCH,DIRECT']",
            "a: &a {mitm: null}\nb: &b {mode: rule}\n<<: [*a, *b]\nrules: ['MATCH,DIRECT']",
        ] {
            let err = parse(smuggled, &Settings::default(), false).unwrap_err();
            assert!(
                err.to_string().contains("Surge modules"),
                "{smuggled}: {err:#}"
            );
        }
        let yaml12 = "%YAML 1.2\n---\nmode: rule\nrules: ['MATCH,DIRECT']\n";
        let (raw, _) = parse(yaml12, &Settings::default(), false)?;
        assert_eq!(raw.mode.as_deref(), Some("rule"));
        Ok(())
    }

    #[test]
    fn source_open_rejects_symlinks_and_fifos_without_blocking() -> Result<()> {
        let dir = tempfile::tempdir()?;
        let target = dir.path().join("real.yaml");
        std::fs::write(&target, "mode: rule\n")?;
        let link = dir.path().join("link.yaml");
        std::os::unix::fs::symlink(&target, &link)?;
        assert!(Source::open(&link, 1024).is_err());

        let fifo = dir.path().join("pipe.yaml");
        let c_path = std::ffi::CString::new(fifo.as_os_str().as_encoded_bytes())?;
        // SAFETY: c_path is a valid NUL-terminated path in our temporary directory.
        assert_eq!(unsafe { libc::mkfifo(c_path.as_ptr(), 0o600) }, 0);
        assert!(Source::open(&fifo, 1024).is_err());
        Ok(())
    }
}
