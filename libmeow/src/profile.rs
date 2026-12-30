//! Admission shared by the editor and Network Extension. Only the extension
//! commits a prepared configuration. User YAML is never rewritten here.
use anyhow::{bail, ensure, Context, Result};
use ipnet::IpNet;
use meow_common::{Rule, RuleType};
use meow_config::raw::RawConfig;
use serde::{Deserialize, Serialize};
use serde_json::Value;
use sha2::{Digest, Sha256};
use std::{
    fs::File,
    io::Read,
    net::{IpAddr, Ipv4Addr, Ipv6Addr, SocketAddr},
    path::{Component, Path},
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

    fn providers(&mut self, root: &Path, raw: &RawConfig) -> Result<()> {
        let Ok(dir) = root.join("Working").canonicalize() else {
            return Ok(());
        };
        // Match meow-config's implicit cache names. Uncached remote payloads
        // have no known size yet. Never fetch them during this preflight.
        let mut charge = |kind: &str, path: Option<&str>, default: String| -> Result<()> {
            if matches!(kind, "file" | "http") {
                if let Ok(path) = dir.join(path.unwrap_or(&default)).canonicalize() {
                    ensure!(path.starts_with(&dir), "Invalid provider path");
                    let info = path.metadata()?;
                    if info.is_file() {
                        self.charge(info.len(), 6)?;
                    }
                }
            }
            Ok(())
        };
        for (name, provider) in raw.rule_providers.iter().flatten() {
            charge(
                &provider.provider_type,
                provider.path.as_deref(),
                format!("rule-providers/{name}.yaml"),
            )?;
        }
        for (name, provider) in raw.proxy_providers.iter().flatten() {
            charge(
                &provider.provider_type,
                provider.path.as_deref(),
                format!("provider_{name}.yaml"),
            )?;
        }
        Ok(())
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
        let file = File::open(path).context("Cannot open a configuration file")?;
        let info = file.metadata()?;
        ensure!(
            info.is_file() && info.len() <= max && !path.is_symlink(),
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
    budget.providers(root, &raw)?;
    Ok(Candidate {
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
fn dns_rule(input: &str) -> Result<DnsRule> {
    let (tcp, udp, raw) = match input.split_once("://") {
        Some(("tcp", addr)) => (true, false, addr),
        Some(("udp", addr)) => (false, true, addr),
        Some(_) => bail!("Unknown tun.dns-hijack protocol"),
        None => (true, true, input),
    };
    let addr = raw
        .replacen("any:", "0.0.0.0:", 1)
        .parse::<SocketAddr>()
        .context("Invalid tun.dns-hijack address")?;
    ensure!(addr.port() != 0, "Invalid tun.dns-hijack port");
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
        Some(Some("profile")) => bail!("This profile requests scoped iOS tunnel routes"),
        None | Some(Some("full")) => false,
        _ => bail!("Invalid proxycat-ios-route-mode"),
    };
    let tun = raw.tun.take().unwrap_or_default();
    let loopback: Vec<IpAddr> = tun
        .extra
        .get("loopback-address")
        .map(|v| serde_json::from_value(v.0.clone()))
        .transpose()
        .context("Invalid tun.loopback-address")?
        .unwrap_or_default();
    ensure!(
        loopback
            .iter()
            .all(|addr| !addr.is_unspecified() && !addr.is_multicast()),
        "Invalid loopback address"
    );
    let mut routes = Vec::<IpNet>::new();
    if scoped {
        ensure!(
            tun.route_exclude_address.is_none()
                && !tun
                    .extra
                    .keys()
                    .any(|k| k.contains("route-address") || k.contains("route-exclude")),
            "Scoped routes require explicit CIDRs only"
        );
        let rs = tun
            .route_address
            .as_ref()
            .and_then(Value::as_array)
            .context("Scoped routes require tun.route-address")?;
        ensure!(!rs.is_empty(), "Missing tun.route-address");
        for v in rs {
            routes.push(
                v.as_str()
                    .context("Expected CIDR")?
                    .parse()
                    .context("Invalid tun.route-address CIDR")?,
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
        .map(|v| v.0.as_str().context("Invalid tun.dns-mode"))
        .transpose()?
        .unwrap_or("hijack");
    ensure!(
        matches!(mode, "disabled" | "hijack" | ""),
        "Unsupported tun.dns-mode (expected hijack or disabled)"
    );
    for input in tun.dns_hijack.iter().flatten() {
        dns.push(dns_rule(input)?);
    }
    ensure!(
        mode != "disabled" || dns.is_empty(),
        "tun.dns-mode disabled conflicts with tun.dns-hijack"
    );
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
// Provider caches share Working with the UI and the recorder. In
// particular, an HTTP provider must never overwrite a served web asset.
fn validate_provider_paths(raw: &RawConfig) -> Result<()> {
    let rules = raw.rule_providers.iter().flatten().map(|(name, provider)| {
        provider
            .path
            .clone()
            .unwrap_or_else(|| format!("rule-providers/{name}.yaml"))
    });
    let proxies = raw
        .proxy_providers
        .iter()
        .flatten()
        .map(|(name, provider)| {
            provider
                .path
                .clone()
                .unwrap_or_else(|| format!("provider_{name}.yaml"))
        });
    for name in rules.chain(proxies) {
        let mut parts = Path::new(&name)
            .components()
            .filter(|p| *p != Component::CurDir);
        let Some(Component::Normal(first)) = parts.next() else {
            bail!("Expected a relative provider path");
        };
        let first = first.to_string_lossy().to_lowercase();
        ensure!(
            !matches!(
                first.as_str(),
                "ui" | "capture"
                    | "cache.db"
                    | "geoip.metadb"
                    | "geoip.dat"
                    | "geosite.dat"
                    | "country.mmdb"
                    | "asn.mmdb"
            ) && !first.starts_with('.')
                && parts.all(|p| matches!(p, Component::Normal(_))),
            "Reserved or invalid provider path"
        );
    }
    Ok(())
}

pub fn parse(yaml: &str, settings: &Settings, ios: bool) -> Result<(RawConfig, NetworkPlan)> {
    ensure!(
        !yaml.trim().is_empty() && yaml.len() <= 32 << 20,
        "Invalid YAML profile size"
    );
    let mut raw = meow_config::parse_raw_yaml(yaml)?;
    // Check mapping keys as well as RawConfig. YAML null maps to None for
    // optional fields, and must not smuggle a reserved key through an edit.
    #[derive(Deserialize)]
    #[serde(transparent)]
    struct Keys(std::collections::BTreeMap<String, serde::de::IgnoredAny>);
    let keys: Keys =
        serde_yaml::from_str(yaml).map_err(|_| anyhow::anyhow!("Expected one YAML mapping"))?;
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
    ensure!(
        !keys
            .0
            .keys()
            .chain(raw.extra.keys())
            .any(|k| reserved.iter().any(|name| k.eq_ignore_ascii_case(name)))
            && raw.mitm.is_none()
            && raw.module.is_none()
            && raw.script.is_none(),
        "Import HTTPS rules separately as Surge modules"
    );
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
    raw.geo_auto_update = Some(false);
    raw.logbook = None;
    raw.traffic_ledger = None;
    ensure!(
        raw.subscriptions.as_ref().is_none_or(Vec::is_empty),
        "Manage subscriptions in Profiles"
    );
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

// In offline mode the kernel deliberately creates empty indexes when
// databases are absent. An empty registered provider can also stand for a
// failed download or an unreadable cache. Check the installed objects,
// including predicates nested under logic and conditional sub-rules.
pub(crate) fn unverified(rule: &dyn Rule) -> Option<&'static str> {
    use meow_rules::logic::{AndRule, NotRule, OrRule};
    use meow_rules::sub_rule::SubRuleRule;
    match rule.rule_type() {
        RuleType::GeoIp
        | RuleType::SrcGeoIp
        | RuleType::IpAsn
        | RuleType::SrcIpAsn
        | RuleType::GeoSite
            if rule.never_matches() =>
        {
            Some("geo")
        }
        RuleType::RuleSet if rule.size() == 0 => Some("provider"),
        RuleType::SubRule => rule
            .as_any()?
            .downcast_ref::<SubRuleRule>()?
            .cond()
            .and_then(unverified),
        RuleType::And => rule
            .as_any()?
            .downcast_ref::<AndRule>()?
            .sub_rules()
            .iter()
            .find_map(|r| unverified(r.as_ref())),
        RuleType::Or => rule
            .as_any()?
            .downcast_ref::<OrRule>()?
            .sub_rules()
            .iter()
            .find_map(|r| unverified(r.as_ref())),
        RuleType::Not => unverified(rule.as_any()?.downcast_ref::<NotRule>()?.inner()),
        _ => None,
    }
}

type Adapters =
    std::collections::HashMap<smol_str::SmolStr, std::sync::Arc<dyn meow_common::Proxy>>;
type Blocks = meow_config::sub_rules_parser::SubRuleBlocks;

// Called by start and reload after their real dependency load. Saving an
// offline profile only checks its syntax and policy references.
pub fn targets(proxies: &Adapters, rules: &[Box<dyn Rule>], blocks: &Blocks) -> Result<()> {
    check_policies(proxies, rules, blocks)?;
    for rule in rules.iter().chain(blocks.values().flat_map(|b| b.iter())) {
        if let Some(reason) = unverified(rule.as_ref()) {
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
                targets(&cfg.proxies, &cfg.rules, &cfg.sub_rules)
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
        assert!(targets(&cfg.proxies, &cfg.rules, &cfg.sub_rules).is_err());
        Ok(())
    }
}
