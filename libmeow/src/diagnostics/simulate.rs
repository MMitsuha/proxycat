use super::syntax::{document, empty_geo_context, Document};
use crate::profile::{is_comment_or_blank, ProviderChecks};
use anyhow::{ensure, Context, Result};
use meow_common::{
    AdapterType, ConnType, Metadata, Network, Rule, RuleMatchHelper, RuleType, TargetCheck,
    TargetProbe,
};
use serde_json::{json, Value};
use std::{collections::HashMap, net::IpAddr, path::Path};

fn input(v: &Value, answer: &str) -> std::result::Result<(String, Metadata), &'static str> {
    let destination = v["destination"].as_str().unwrap_or_default().trim();
    if destination.is_empty() || destination.chars().any(char::is_whitespace) {
        return Err("destination");
    }
    let (host, port) = if let Ok(ip) = destination.parse::<IpAddr>() {
        (ip.to_string(), 443)
    } else {
        let url = if destination.contains("://") {
            url::Url::parse(destination)
        } else {
            url::Url::parse(&format!("https://{destination}"))
        }
        .map_err(|_| "destination")?;
        if !url.username().is_empty() || url.password().is_some() {
            return Err("destination");
        }
        (
            url.host_str()
                .ok_or("destination")?
                .trim_matches(['[', ']'])
                .trim_end_matches('.')
                .to_owned(),
            url.port_or_known_default().ok_or("port")?,
        )
    };
    let port = match v["port"].as_str().unwrap_or_default().trim() {
        "" => port,
        s => s.parse().map_err(|_| "port")?,
    };
    if port == 0 {
        return Err("port");
    }
    let field = |key: &str| v["metadata"][key].as_str().unwrap_or_default().trim();
    let mut meta = Metadata {
        dst_port: port,
        network: match v["network"].as_str() {
            Some("TCP") => Network::Tcp,
            Some("QUIC" | "UDP") => Network::Udp,
            _ => return Err("network"),
        },
        ..Default::default()
    };
    meta.dst_ip = host.parse().ok();
    if meta.dst_ip.is_none() {
        meta.host = host.as_str().into();
    }
    for value in [field("destinationIP"), answer] {
        if !value.is_empty() {
            meta.dst_ip = Some(value.parse().map_err(|_| "metadata")?);
        }
    }
    if !field("sourceIP").is_empty() {
        meta.src_ip = Some(field("sourceIP").parse().map_err(|_| "metadata")?);
    }
    if !field("sourcePort").is_empty() {
        meta.src_port = field("sourcePort").parse().map_err(|_| "metadata")?;
    }
    if !field("inboundPort").is_empty() {
        meta.in_port = field("inboundPort").parse().map_err(|_| "metadata")?;
    }
    if !field("uid").is_empty() {
        meta.uid = Some(field("uid").parse().map_err(|_| "metadata")?);
    }
    if !field("dscp").is_empty() {
        let value = field("dscp").parse().map_err(|_| "metadata")?;
        if value > 63 {
            return Err("metadata");
        }
        meta.dscp = Some(value);
    }
    meta.process_path = field("processPath").into();
    meta.process = if field("process").is_empty() {
        field("processPath").rsplit('/').next().unwrap_or_default()
    } else {
        field("process")
    }
    .into();
    meta.in_name = field("inboundName").into();
    meta.sniff_host = field("sniffHost").to_ascii_lowercase().into();
    if !field("inboundUser").is_empty() {
        meta.in_user = Some(field("inboundUser").into());
    }
    meta.set_rematch_name(field("rematchName"));
    meta.conn_type = match field("inboundType").to_ascii_uppercase().as_str() {
        "" | "TUN" => ConnType::Tun,
        "HTTP" => ConnType::Http,
        "HTTPS" => ConnType::Https,
        "SOCKS5" => ConnType::Socks5,
        "INNER" => ConnType::Inner,
        "VLESS" => ConnType::Vless,
        "ANYTLS" => ConnType::Anytls,
        "TPROXY" => ConnType::TProxy,
        _ => return Err("metadata"),
    };
    Ok((host, meta))
}

fn reason(rule: &dyn Rule, m: &Metadata) -> (&'static str, bool) {
    use RuleType::*;
    let kind = rule.rule_type();
    if rule.should_resolve_ip() && m.dst_ip.is_none() {
        return ("dns", true);
    }
    if rule.should_find_process()
        && m.process.is_empty()
        && m.process_path.is_empty()
        && m.uid.is_none()
    {
        return ("process", true);
    }
    if match kind {
        InPort => m.in_port == 0,
        InName => m.in_name.is_empty(),
        InUser => m.in_user.is_none(),
        SrcIpCidr | SrcGeoIp | SrcIpAsn | SrcIpSuffix => m.src_ip.is_none(),
        SrcPort => m.src_port == 0,
        Dscp => m.dscp.is_none(),
        _ => false,
    } {
        return ("context", true);
    }
    (
        match kind {
            Domain | DomainSuffix | DomainKeyword | DomainRegex | DomainWildcard | GeoSite => {
                "domainMismatch"
            }
            IpCidr | SrcIpCidr | IpSuffix | SrcIpSuffix | GeoIp | SrcGeoIp | IpAsn | SrcIpAsn => {
                "ipMismatch"
            }
            InPort | SrcPort | DstPort => "portMismatch",
            Network => "networkMismatch",
            ProcessPath | ProcessName | ProcessNameRegex | ProcessPathRegex
            | ProcessNameWildcard | ProcessPathWildcard | Uid => "processMismatch",
            RuleSet => "outsideSet",
            SubRule | And | Not | Or => "logicMismatch",
            _ => "contextMismatch",
        },
        false,
    )
}

// Match the tunnel's read-only unwrap walk. PASS skips a top-level
// candidate. PASS-RULE skips only a member inside a sub-rule block.
struct Probe<'a> {
    built: &'a meow_config::RebuildResult,
    meta: &'a Metadata,
}

impl Probe<'_> {
    fn unwraps_to(&self, name: &str, kind: AdapterType) -> bool {
        let Some(mut proxy) = self.built.proxies.get(name).cloned() else {
            return false;
        };
        for _ in 0..16 {
            if proxy.adapter_type() == kind {
                return true;
            }
            let Some(next) = proxy.unwrap_proxy(self.meta, false) else {
                return false;
            };
            proxy = next;
        }
        proxy.adapter_type() == kind
    }
}

impl TargetProbe for Probe<'_> {
    fn check(&self, name: &str) -> TargetCheck {
        let Some(proxy) = self.built.proxies.get(name) else {
            return TargetCheck::Missing;
        };
        if self.unwraps_to(name, AdapterType::Pass) {
            return TargetCheck::Pass;
        }
        if self.unwraps_to(name, AdapterType::Rematch) {
            return TargetCheck::Rematch;
        }
        if self.meta.network == Network::Udp && !proxy.support_udp() {
            return if proxy.is_dialer_proxy_non_transparent() {
                TargetCheck::Unusable
            } else {
                TargetCheck::Missing
            };
        }
        TargetCheck::Usable
    }
    fn is_pass_rule(&self, name: &str) -> bool {
        self.unwraps_to(name, AdapterType::PassRule)
    }
}

struct Simulation<'a> {
    doc: &'a Document,
    built: &'a meow_config::RebuildResult,
    meta: Metadata,
    checks: &'a ProviderChecks,
    issues: Vec<Value>,
    trace: Option<Vec<Value>>,
}

impl Simulation<'_> {
    fn step(&mut self, loc: &Value, reason: &str, uncertain: bool) {
        let step = json!({"rule":loc,"reason":reason});
        if let Some(trace) = &mut self.trace {
            if trace.len() < 4096 {
                trace.push(step.clone());
            }
        }
        if uncertain && self.issues.len() < 256 {
            self.issues.push(step);
        }
    }

    fn check(&mut self, rule: &dyn Rule, mut loc: Value, depth: usize) -> Option<(String, Value)> {
        let probe = Probe {
            built: self.built,
            meta: &self.meta,
        };
        let found = rule.match_and_resolve(&self.meta, &RuleMatchHelper, &probe);
        // Record the source of an unavailable predicate before a successful
        // inner trace can replace the location with that of its winning rule.
        if let Some(reason) = self.checks.unverified(rule) {
            self.step(&loc, reason, true);
            found?;
        }
        let mut miss = reason(rule, &self.meta);
        if let Some(sub) = rule
            .as_any()
            .and_then(|a| a.downcast_ref::<meow_rules::sub_rule::SubRuleRule>())
        {
            // A plain block with outstanding IP demand must wait as a unit.
            // A conditional block first checks its predicate. The recursive
            // walk recovers source locations only, never the routing verdict.
            let blocked = !sub.is_staged() && rule.should_resolve_ip() && !self.meta.resolved();
            let enter = sub
                .cond()
                .is_none_or(|cond| cond.match_metadata(&self.meta, &RuleMatchHelper));
            if !enter {
                if let Some(cond) = sub.cond() {
                    miss = reason(cond, &self.meta);
                }
            } else if depth < 16 && !blocked {
                if let Some(block) = self.built.sub_rules.get(rule.adapter()) {
                    self.step(&loc, "enter", false);
                    if let Some((candidate, inner)) = self.walk(block, rule.adapter(), depth + 1) {
                        if found == Some(candidate.as_str()) {
                            loc = inner;
                        }
                    }
                }
            }
        }
        let Some(name) = found else {
            self.step(&loc, miss.0, miss.1);
            return None;
        };
        let probe = Probe {
            built: self.built,
            meta: &self.meta,
        };
        if depth != 0 {
            if name == "PASS-RULE" || probe.is_pass_rule(name) {
                self.step(&loc, "pass", false);
                return None;
            }
            return Some((name.to_owned(), loc));
        }
        match probe.check(name) {
            TargetCheck::Pass => {
                self.step(&loc, "pass", false);
                return None;
            }
            TargetCheck::Missing => {
                self.step(&loc, "unsupported", true);
                return None;
            }
            TargetCheck::Unusable | TargetCheck::Rematch => self.step(&loc, "unsupported", true),
            TargetCheck::Usable => self.step(&loc, "match", false),
        }
        Some((name.to_owned(), loc))
    }

    fn walk(
        &mut self,
        rules: &[Box<dyn Rule>],
        scope: &str,
        depth: usize,
    ) -> Option<(String, Value)> {
        let entries = self.doc.list(scope);
        for (rule, (index, row)) in rules.iter().zip(
            entries
                .iter()
                .enumerate()
                .filter(|(_, r)| !is_comment_or_blank(&r.value)),
        ) {
            let loc = json!({"position":index+1,"line":row.referenced.line(),"text":row.value,"scope":scope,"module":false});
            if let Some(hit) = self.check(rule.as_ref(), loc, depth) {
                return Some(hit);
            }
        }
        None
    }
}

// A missing file yields an empty index/set in offline mode, while a
// corrupt local file aborts the whole rebuild. For simulation only, send
// the latter through the same missing-file path so the real rules and
// earlier deterministic hits survive. Never alter the stored profile,
// touch the cache, weaken strict parsing or retry a configuration error.
fn simulation_config(
    raw: &mut meow_config::raw::RawConfig,
    home: &Path,
) -> Result<(meow_config::RebuildResult, ProviderChecks)> {
    crate::offline(|| {
        let build = |config: &meow_config::raw::RawConfig| {
            let built = meow_config::rebuild_from_raw_with_cache_dir(config, Some(home), None)?;
            let checks = ProviderChecks::rebuilt(config, &built, home);
            anyhow::Ok((built, checks))
        };
        let mut failure = match build(raw) {
            Ok(built) => return Ok(built),
            Err(error) => error,
        };
        let missing = format!(".unavailable-{}", uuid::Uuid::new_v4());
        ensure!(!home.join(&missing).try_exists()?, "Ambiguous cache path");
        // The pinned loader wraps MMDB failures as strings. Limit retries
        // to the two exact load/index error families and a single pass over
        // strict local providers. Path and definition defects stay errors.
        let mut checked_files = false;
        for _ in 0..3 {
            let message = failure.to_string();
            if message.starts_with("Failed to load GeoIP database at ")
                || message.starts_with("failed to build GeoIP country index:")
            {
                raw.geodata.get_or_insert_default().mmdb_path = Some(missing.clone());
            } else if message.starts_with("Failed to load GeoLite2-ASN database at ")
                || message.starts_with("failed to build ASN index:")
            {
                raw.geodata.get_or_insert_default().asn_path = Some(missing.clone());
            } else if !checked_files && failure.is::<meow_config::RuleAdmissionRejection>() {
                checked_files = true;
                let mut changed = false;
                let context = empty_geo_context();
                for (name, file) in raw
                    .rule_providers
                    .iter_mut()
                    .flatten()
                    .filter(|(_, p)| p.provider_type == "file")
                {
                    let one = HashMap::from([(name.clone(), file.clone())]);
                    let probe = meow_config::rule_provider::load_providers(
                        &one,
                        Some(home),
                        &context,
                        None,
                        true,
                    );
                    if probe.is_err_and(|e| e.is::<meow_config::RuleAdmissionRejection>()) {
                        file.path = Some(missing.clone());
                        changed = true;
                    }
                }
                if !changed {
                    return Err(failure);
                }
            } else {
                return Err(failure);
            }
            failure = match build(raw) {
                Ok(built) => return Ok(built),
                Err(error) => error,
            };
        }
        Err(failure)
    })
}

pub(super) fn simulate(yaml: &str, args: &Value, root: &Path) -> Result<Value> {
    let q = &args["batch"];
    let cases = q["cases"].as_array().context("Missing cases")?;
    let doc = document(yaml)?;
    let (mut raw, _) = crate::profile::parse(yaml, &Default::default(), cfg!(target_os = "ios"))?;
    let mode = raw.mode.as_deref().unwrap_or("rule").to_ascii_lowercase();
    let modules = args["modules"].as_str().unwrap_or_default();
    let extra = crate::surge::parsed_rule_lines(
        modules.as_bytes(),
        q["profileID"].as_str().unwrap_or_default(),
    )?;
    let (built, checks) = simulation_config(&mut raw, &root.join("Working"))?;
    crate::profile::check_policies(&built.proxies, &built.rules, &built.sub_rules)?;
    let mut results = Vec::new();
    for (i, case) in cases.iter().enumerate() {
        let answer = q["resolvedIPs"][i].as_str().unwrap_or_default();
        let (host, mut meta) = match input(case, answer) {
            Ok(x) => x,
            Err(code) => {
                results.push(json!({"host":"","port":0,"error":code,"policy":"","mode":mode,"group":false,"issues":[]}));
                continue;
            }
        };
        if meta.dst_ip.is_none() {
            if let Some(mapping) = raw.hosts.as_ref().and_then(|m| m.get(host.as_str())) {
                if let [ip] = mapping.as_slice()[..] {
                    meta.dst_ip = ip.parse().ok();
                }
            }
        }
        let mut sim = Simulation {
            doc: &doc,
            built: &built,
            checks: &checks,
            meta,
            trace: q["trace"].as_bool().unwrap_or(false).then(Vec::new),
            issues: vec![],
        };
        let (policy, matched) = if mode != "rule" {
            (mode.to_uppercase(), Value::Null)
        } else {
            let hit = extra.iter().enumerate().find_map(|(k, entry)| {
                sim.check(
                    entry.rule.as_ref(),
                    json!({"line":entry.line,"text":entry.text,"position":k+1,"scope":entry.module_id,"module":true}),
                    0,
                )
            });
            hit.or_else(|| sim.walk(&built.rules, "", 0))
                .unwrap_or_else(|| ("DIRECT".into(), Value::Null))
        };
        let group = doc.proxy_groups.iter().any(|g| g.value.name == policy);
        results.push(json!({"host":host,"port":sim.meta.dst_port,"mode":mode,"group":group,"policy":policy,"match":matched,"trace":sim.trace,"address":sim.meta.dst_ip,"issues":sim.issues}));
    }
    Ok(json!(results))
}
