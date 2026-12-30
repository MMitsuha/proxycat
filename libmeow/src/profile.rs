//! Admission shared by the editor and Network Extension. Only the extension
//! commits a prepared configuration. User YAML is never rewritten here.
use anyhow::{bail, ensure, Context, Result};
use ipnet::IpNet;
use meow_config::raw::RawConfig;
use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::{
    net::{IpAddr, Ipv4Addr, Ipv6Addr, SocketAddr},
    path::{Component, Path, PathBuf},
};

#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct NetworkPlan {
    pub scoped: bool,
    pub ipv4: Vec<Route4>,
    pub ipv6: Vec<Route6>,
    pub hide_badge: bool,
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
    pub root: PathBuf,
    pub settings: Settings,
    pub plan: NetworkPlan,
    pub raw: RawConfig,
    pub modules: Vec<u8>,
    pub revision: [u8; 32],
}

// The host atomically replaces each source file. Read one coherent candidate,
// then compare its digest after any slow provider loads, before publication.
fn read(path: &Path, max: u64) -> Result<Vec<u8>> {
    use std::io::Read;
    let file = std::fs::File::open(path).context("Cannot open a configuration file")?;
    let info = file.metadata()?;
    ensure!(
        info.is_file() && info.len() <= max && !path.is_symlink(),
        "Invalid configuration file"
    );
    let mut data = Vec::with_capacity(info.len() as usize);
    file.take(max + 1).read_to_end(&mut data)?;
    ensure!(data.len() as u64 <= max, "Configuration file too large");
    Ok(data)
}
pub fn settings(root: &Path) -> Result<Settings> {
    let s: Settings = serde_json::from_slice(&read(&root.join("runtime_settings.json"), 1 << 20)?)?;
    ensure!(s.log_level <= 4, "Invalid recording level");
    Ok(s)
}
struct Sources {
    settings: Settings,
    yaml: Vec<u8>,
    modules: Vec<u8>,
    digest: [u8; 32],
}
fn sources(root: &Path) -> Result<Sources> {
    let prefs = read(&root.join("runtime_settings.json"), 1 << 20)?;
    let settings: Settings = serde_json::from_slice(&prefs)?;
    ensure!(settings.log_level <= 4, "Invalid recording level");
    let id =
        uuid::Uuid::parse_str(&settings.active_id).context("Select a profile before connecting")?;
    let profiles = root.join("Profiles");
    ensure!(!profiles.is_symlink(), "Invalid profiles directory");
    let index = read(&profiles.join("index.json"), 8 << 20)?;
    let entries: Vec<ProfileEntry> = serde_json::from_slice(&index)?;
    let mut found = entries
        .iter()
        .filter(|e| uuid::Uuid::parse_str(&e.id).ok() == Some(id));
    let entry = found.next().context("Selected profile is missing")?;
    let mut parts = Path::new(&entry.name).components();
    ensure!(
        found.next().is_none()
            && matches!(parts.next(), Some(Component::Normal(_)))
            && parts.next().is_none(),
        "Invalid profile index"
    );
    let yaml = read(&profiles.join(&entry.name), 32 << 20)?;
    let catalog = root.join("surge.json");
    let modules = match catalog.symlink_metadata() {
        Ok(_) => read(&catalog, 8 << 20)?,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => b"[]".to_vec(),
        Err(e) => return Err(e.into()),
    };
    use sha2::{Digest, Sha256};
    let mut digest = Sha256::new();
    for data in [&prefs, &index, &yaml, &modules] {
        digest.update((data.len() as u64).to_be_bytes());
        digest.update(data);
    }
    Ok(Sources {
        settings,
        yaml,
        modules,
        digest: digest.finalize().into(),
    })
}
pub fn load(root: &Path) -> Result<Candidate> {
    let source = sources(root)?;
    let (raw, plan) = parse(
        std::str::from_utf8(&source.yaml)?,
        &source.settings,
        cfg!(target_os = "ios"),
    )?;
    Ok(Candidate {
        root: root.to_path_buf(),
        settings: source.settings,
        plan,
        raw,
        modules: source.modules,
        revision: source.digest,
    })
}
pub fn unchanged(root: &Path, revision: [u8; 32]) -> Result<()> {
    ensure!(
        sources(root)?.digest == revision,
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
        matches!(mode, "native" | "disabled" | "hijack" | ""),
        "Invalid tun.dns-mode"
    );
    for input in tun.dns_hijack.iter().flatten() {
        dns.push(dns_rule(input)?);
    }
    if mode == "disabled" || mode == "native" {
        dns.clear();
    }
    if !scoped {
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
        loopback,
        dns,
    })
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

// Strict rule syntax alone doesn't prove a policy exists. Check the concrete
// adapter table, including all sub-rule blocks, on each of the three paths.
pub fn targets(
    proxies: &std::collections::HashMap<smol_str::SmolStr, std::sync::Arc<dyn meow_common::Proxy>>,
    rules: &[Box<dyn meow_common::Rule>],
    blocks: &std::collections::HashMap<String, meow_rules::sub_rule::SubRuleBlock>,
) -> Result<()> {
    for rule in rules.iter().chain(blocks.values().flat_map(|b| b.iter())) {
        let name = rule.adapter();
        if rule.rule_type() == meow_common::RuleType::SubRule {
            ensure!(blocks.contains_key(name), "Unknown sub-rule: {name}");
        } else {
            ensure!(proxies.contains_key(name), "Unknown rule policy: {name}");
        }
    }
    Ok(())
}

// Offline validation is process-global upstream. Host and extension are separate
// processes; in-process command tests still serialize with configuration changes.
pub fn validate(mut raw: RawConfig, root: &Path) -> Result<()> {
    let _guard = meow_api::routes::CONFIG_MUTATION.blocking_lock();
    let previous = meow_config::is_offline_validate();
    let ua = meow_common::global_ua();
    struct Restore(bool, Option<String>);
    impl Drop for Restore {
        fn drop(&mut self) {
            meow_config::set_offline_validate(self.0);
            meow_common::set_global_ua(self.1.as_deref());
        }
    }
    let _restore = Restore(previous, ua.as_deref().map(str::to_owned));
    meow_config::set_offline_validate(true);
    // Do not touch selection/cache state when editing a document.
    raw.profile.get_or_insert_default().store_selected = Some(false);
    let home = root.join("Working");
    let cfg = crate::runtime().block_on(meow_config::build_config(raw, Some(&home)))?;
    ensure!(
        cfg.dropped_providers.is_empty(),
        "A provider could not be loaded"
    );
    targets(&cfg.proxies, &cfg.rules, &cfg.sub_rules)
}

#[cfg(test)]
mod tests {
    use super::*;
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
        assert!(plan("tun: {dns-hijack: [bogus]}", true).is_err());
        let full = plan("rules: ['MATCH,DIRECT']", true).unwrap();
        assert_eq!(full.ipv4[0].mask.to_string(), "0.0.0.0");
        assert_eq!(full.ipv6[0].bits, 0);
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
        assert!(load(root).is_err());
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
        assert!(load(root).is_err());
    }
}
