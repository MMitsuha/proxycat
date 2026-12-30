//! Reuse the kernel rule objects for local simulation. Keep locations in the
//! submitted YAML, not an intermediate serialized RawConfig.
use anyhow::{bail, ensure, Context, Result};
use meow_common::{ConnType, Metadata, Network, Rule, RuleMatchHelper, RuleType};
use serde::Deserialize;
use serde_json::{json, Value};
use serde_saphyr::Spanned;
use std::{
    collections::{BTreeMap, HashMap, HashSet},
    net::IpAddr,
    path::Path,
};

#[derive(Deserialize, Default)]
#[serde(default, rename_all = "kebab-case")]
struct Document {
    rules: Vec<Spanned<String>>,
    sub_rules: BTreeMap<String, Vec<Spanned<String>>>,
    proxies: Vec<Spanned<Named>>,
    proxy_groups: Vec<Spanned<Named>>,
}
#[derive(Default, Deserialize)]
#[serde(default)]
struct Named {
    name: String,
    proxies: Vec<String>,
    #[serde(rename = "use")]
    providers: Vec<String>,
}
fn document(yaml: &str) -> Result<Document> {
    let doc = meow_common::yaml::run_on_parse_stack(yaml, |text| {
        let opts = serde_saphyr::options! {with_snippet:false,strict_booleans:true,reject_unsupported_tags:true,
        budget:serde_saphyr::budget!{max_depth:meow_common::yaml::MAX_DEPTH},};
        serde_saphyr::from_str_with_options(text, opts)
    })??;
    Ok(doc)
}

const BUILTINS: [&str; 7] = [
    "DIRECT",
    "REJECT",
    "REJECT-DROP",
    "COMPATIBLE",
    "PASS",
    "PASS-RULE",
    "GLOBAL",
];
impl Document {
    fn list(&self, scope: &str) -> &[Spanned<String>] {
        if scope.is_empty() {
            &self.rules
        } else {
            self.sub_rules.get(scope).map_or(&[], Vec::as_slice)
        }
    }
    fn names(&self) -> Vec<&str> {
        BUILTINS
            .into_iter()
            .chain(
                self.proxy_groups
                    .iter()
                    .chain(&self.proxies)
                    .map(|v| v.value.name.as_str()),
            )
            .collect()
    }
}
fn target(text: &str) -> Option<(usize, usize)> {
    let (kind, _) = text.split_once(',')?;
    if kind.trim().eq_ignore_ascii_case("SUB-RULE") {
        return None;
    }
    let mut end = text.len();
    loop {
        let offset = text[..end].rfind(',')?;
        let value = text[offset + 1..end].trim();
        if matches!(
            value.to_ascii_lowercase().as_str(),
            "no-resolve" | "src" | "no-drop"
        ) {
            end = offset;
            continue;
        }
        let start =
            offset + 1 + text[offset + 1..end].len() - text[offset + 1..end].trim_start().len();
        return (!value.is_empty()).then_some((start, start + value.len()));
    }
}
fn location(yaml: &str, args: &Value) -> Result<Value> {
    let doc = document(yaml)?;
    let scope = args["scope"].as_str().unwrap_or_default();
    let pos = args["position"].as_u64().context("Missing rule index")? as usize;
    let row = doc
        .list(scope)
        .get(pos.checked_sub(1).context("Invalid index")?)
        .context("Rule no longer exists")?;
    let text = row.value.as_str();
    ensure!(
        args["line"] == row.referenced.line() && args["text"] == text,
        "The source rule changed"
    );
    let span = target(text);
    let policy = span.map(|(a, b)| &text[a..b]).unwrap_or_default();
    let names = doc.names();
    let Some(replacement) = args["target"].as_str() else {
        return Ok(json!({"policy":policy,"choices":names}));
    };
    ensure!(
        names.contains(&replacement)
            && !replacement.is_empty()
            && replacement.trim() == replacement
            && !replacement.contains([',', '\r', '\n', '\0']),
        "Invalid policy"
    );
    let (start, end) = span.context("Edit this rule in YAML")?;
    ensure!(
        row.referenced == row.defined && !text.contains(['\n', '\r']),
        "Edit aliased or multiline rules in YAML"
    );
    let offset = row
        .referenced
        .span()
        .byte_offset()
        .context("Missing YAML offset")? as usize;
    let rest = yaml.get(offset..).context("Invalid YAML offset")?;
    let quote = usize::from(rest.starts_with(['\'', '"']));
    ensure!(
        rest[quote..].starts_with(text),
        "Edit escaped rules in YAML"
    );
    let next = format!("{}{}{}", &text[..start], replacement, &text[end..]);
    let mut patched = yaml.to_owned();
    patched.replace_range(offset + quote + start..offset + quote + end, replacement);
    let mut expected = meow_config::parse_raw_yaml(yaml)?;
    let entries = if scope.is_empty() {
        expected.rules.as_mut()
    } else {
        expected.sub_rules.as_mut().and_then(|s| s.get_mut(scope))
    };
    *entries
        .and_then(|e| e.get_mut(pos - 1))
        .context("Missing source rule")? = next;
    ensure!(
        meow_config::raw_config_exact_eq(&expected, &meow_config::parse_raw_yaml(&patched)?),
        "Edit would change other fields"
    );
    Ok(json!(patched))
}
fn finding(code: &str, line: u64, subject: &str) -> Value {
    json!({"code":code,"line":line,"subject":subject})
}
fn doctor(yaml: &str, args: &Value) -> Result<Value> {
    let (Ok(doc), Ok(raw)) = (document(yaml), meow_config::parse_raw_yaml(yaml)) else {
        return Ok(json!([finding("invalidYAML", 0, "")]));
    };
    let mut out = vec![];
    let mut used = HashSet::new();
    let names = doc.names();
    let mut defined = HashMap::new();
    for item in doc.proxies.iter().chain(&doc.proxy_groups) {
        let name = &item.value.name;
        let line = item.referenced.line();
        if name.trim().is_empty() {
            out.push(finding("invalidDefinition", line, ""));
        } else if defined.insert(name, line).is_some() || BUILTINS.contains(&name.as_str()) {
            out.push(finding("duplicateName", line, name));
        }
        for member in &item.value.proxies {
            used.insert(member.as_str());
            if !names.contains(&member.as_str()) {
                out.push(finding("missingTarget", line, member));
            }
        }
        for provider in &item.value.providers {
            if !raw
                .proxy_providers
                .as_ref()
                .is_some_and(|m| m.contains_key(provider))
            {
                out.push(finding("missingProvider", line, provider));
            }
        }
    }
    for entries in std::iter::once(&doc.rules).chain(doc.sub_rules.values()) {
        let mut prior = HashMap::new();
        let mut fallback = None;
        for row in entries {
            let text = row.value.trim();
            let line = row.referenced.line();
            let kind = text
                .split(',')
                .next()
                .unwrap_or_default()
                .to_ascii_uppercase();
            if let Some(prev) = prior.get(text).copied().or(fallback) {
                let mut issue = finding(
                    if prior.contains_key(text) {
                        "duplicateRule"
                    } else {
                        "shadowedRule"
                    },
                    line,
                    "",
                );
                issue["relatedLine"] = json!(prev);
                out.push(issue);
            }
            prior.entry(text).or_insert(line);
            if kind == "SUB-RULE" {
                let name = text.rsplit(',').next().unwrap_or_default().trim();
                if !doc.sub_rules.contains_key(name) {
                    out.push(finding("missingSubRule", line, name));
                }
                continue;
            }
            if kind == "RULE-SET" {
                let p = text.split(',').nth(1).unwrap_or_default().trim();
                if !raw
                    .rule_providers
                    .as_ref()
                    .is_some_and(|m| m.contains_key(p))
                {
                    out.push(finding("missingProvider", line, p));
                }
            }
            if let Some((a, b)) = target(text) {
                let policy = &text[a..b];
                used.insert(policy);
                if !names.contains(&policy) {
                    out.push(finding("missingTarget", line, policy));
                }
                if kind == "MATCH" && !matches!(policy, "PASS" | "PASS-RULE") {
                    fallback = Some(line);
                }
                if !matches!(
                    kind.as_str(),
                    "RULE-SET" | "GEOSITE" | "GEOIP" | "IP-ASN" | "SRC-GEOIP" | "SRC-IP-ASN"
                ) && meow_rules::parse_rule(text, &meow_rules::ParserContext::empty()).is_err()
                {
                    out.push(finding("invalidRule", line, ""));
                }
            } else {
                out.push(finding("invalidRule", line, ""));
            }
        }
    }
    for (items, code) in [
        (&doc.proxies, "unusedNode"),
        (&doc.proxy_groups, "unusedGroup"),
    ] {
        for item in items {
            if !used.contains(item.value.name.as_str()) {
                out.push(finding(code, item.referenced.line(), &item.value.name));
            }
        }
    }
    let level = ["debug", "info", "warning", "error", "silent"]
        .get(args["settings"]["logLevel"].as_u64().unwrap_or(2) as usize)
        .unwrap_or(&"warning");
    let scoped = raw
        .extra
        .get("proxycat-ios-route-mode")
        .is_some_and(|v| v.0 == "profile");
    for (i, line) in yaml.lines().enumerate() {
        let Some((key, _)) = line.split_once(':') else {
            continue;
        };
        let n = i as u64 + 1;
        match key{
            "external-controller"|"external-controller-tls"|"external-controller-unix"|"external-controller-pipe"|"external-ui"|"external-ui-name"|"external-ui-url"|"secret"=>out.push(finding("controller",n,key)),
            "proxycat-ios-route-mode" if scoped=>out.push(finding("scopedRoutes",n,key)),
            "tun" if !scoped=>out.push(finding("managedTunnel",n,key)),
            "log-level" if raw.log_level.as_deref()!=Some(*level)=>out.push(json!({"code":"override","subject":key,"line":n,"value":level})),
            "dns" if raw.dns.as_ref().and_then(|v|v.enhanced_mode.as_deref()).is_some_and(|s|s!="redir-host")=>out.push(json!({"code":"override","subject":"dns.enhanced-mode","line":n,"value":"redir-host"})),
            _=>{}
        }
    }
    if crate::profile::parse(yaml, &Default::default(), true).is_err() {
        out.push(finding("invalidRoutes", 0, "tun"));
    }
    out.sort_by_key(|v| v["line"].as_u64());
    Ok(json!(out))
}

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
struct Simulation<'a> {
    doc: &'a Document,
    built: &'a meow_config::RebuildResult,
    meta: Metadata,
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
    fn check(&mut self, rule: &dyn Rule, loc: Value, depth: usize) -> Option<(String, Value)> {
        let (miss, uncertain) = reason(rule, &self.meta);
        let found = rule.match_and_resolve(&self.meta, &RuleMatchHelper, &|name: &str| {
            self.built.proxies.contains_key(name)
        });
        if let Some(sub) = rule
            .as_any()
            .and_then(|a| a.downcast_ref::<meow_rules::sub_rule::SubRuleRule>())
        {
            if depth < 16
                && sub
                    .cond()
                    .is_none_or(|cond| cond.match_metadata(&self.meta, &RuleMatchHelper))
            {
                if let Some(block) = self.built.sub_rules.get(rule.adapter()) {
                    if let Some(result) = self.walk(block, rule.adapter(), depth + 1) {
                        return Some(result);
                    }
                }
            }
        }
        if let Some(name) = found {
            if name == "PASS" || name == "PASS-RULE" {
                self.step(&loc, "pass", true);
                return None;
            }
            if !self.built.proxies.contains_key(name) {
                self.step(&loc, "unsupported", true);
                return None;
            }
            self.step(&loc, "match", false);
            return Some((name.to_owned(), loc));
        }
        self.step(&loc, miss, uncertain);
        None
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
                .filter(|(_, r)| !r.value.trim().is_empty() && !r.value.trim().starts_with('#')),
        ) {
            let loc = json!({"position":index+1,"line":row.referenced.line(),"text":row.value,"scope":scope,"module":false});
            if let Some(hit) = self.check(rule.as_ref(), loc, depth) {
                return Some(hit);
            }
        }
        None
    }
}
fn simulate(yaml: &str, args: &Value, root: &Path) -> Result<Value> {
    let q = &args["batch"];
    let cases = q["cases"].as_array().context("Missing cases")?;
    let doc = document(yaml)?;
    let (raw, _) = crate::profile::parse(yaml, &Default::default(), cfg!(target_os = "ios"))?;
    let mode = raw.mode.as_deref().unwrap_or("rule").to_ascii_lowercase();
    let modules = args["modules"].as_str().unwrap_or_default();
    let prefix = crate::surge::rule_lines(
        modules.as_bytes(),
        q["profileID"].as_str().unwrap_or_default(),
    )?;
    let lines: Vec<_> = prefix.iter().map(|v| v.2.clone()).collect();
    let extra =
        meow_config::rule_parser::parse_rules(&lines, &meow_rules::ParserContext::empty(), true)?;
    let built = crate::offline(|| {
        meow_config::rebuild_from_raw_with_cache_dir(&raw, Some(&root.join("Working")), None)
    })?;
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
            meta,
            trace: q["trace"].as_bool().unwrap_or(false).then(Vec::new),
            issues: vec![],
        };
        let (policy, matched) =
            if mode != "rule" {
                (mode.to_uppercase(), Value::Null)
            } else {
                let hit = extra.iter().zip(&prefix).enumerate().find_map(
                    |(k, (rule, (id, line, text)))| {
                        sim.check(
                        rule.as_ref(),
                        json!({"line":line,"text":text,"position":k+1,"scope":id,"module":true}),
                        0,
                    )
                    },
                );
                hit.or_else(|| sim.walk(&built.rules, "", 0))
                    .unwrap_or_else(|| ("DIRECT".into(), Value::Null))
            };
        let group = doc.proxy_groups.iter().any(|g| g.value.name == policy);
        results.push(json!({"host":host,"port":sim.meta.dst_port,"mode":mode,"group":group,"policy":policy,"match":matched,"trace":sim.trace,"address":sim.meta.dst_ip,"issues":sim.issues}));
    }
    Ok(json!(results))
}
pub fn dispatch(op: &str, args: &Value, root: &Path) -> Result<Value> {
    let yaml = args["yaml"].as_str().context("Missing YAML")?;
    match op {
        "rules.simulate" => simulate(yaml, args, root),
        "rules.doctor" => doctor(yaml, args),
        "rules.location" => location(yaml, args),
        _ => bail!("Unsupported rule operation"),
    }
}
#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn base_templates_pass_offline_validation_and_exclude_mitm() {
        for yaml in [
            include_str!("../../BundledAssets/default-profile.yaml"),
            include_str!("../../sample-profile.yaml"),
        ] {
            let (raw, plan) = crate::profile::parse(yaml, &Default::default(), false).unwrap();
            assert!(raw.mitm.is_none() && plan.install_dns);
            assert_eq!(raw.rules.as_ref().unwrap().len(), 2);
            let root = tempfile::tempdir().unwrap();
            crate::profile::validate(raw, root.path()).unwrap();
        }
    }
    #[test]
    fn rule_batches_honor_metadata_and_address_overrides() {
        let root = tempfile::tempdir().unwrap();
        let yaml="rules:\n  - IN-TYPE,SOCKS5,DIRECT\n  - AND,((PROCESS-NAME,Browser),(SRC-IP-CIDR,192.0.2.0/24)),REJECT\n  - MATCH,DIRECT";
        let args = json!({"batch":{"cases":[{"destination":"example.org","network":"TCP","metadata":{"processPath":"/tmp/Browser","sourceIP":"192.0.2.1","inboundType":"TUN"}}],"trace":true}});
        let result = simulate(yaml, &args, root.path()).unwrap();
        assert_eq!(result[0]["policy"], "REJECT");
        assert_eq!(result[0]["trace"][0]["reason"], "contextMismatch");
        assert_eq!(result[0]["match"]["line"], 3);
    }
    #[test]
    fn rule_location_preserves_source_and_inline_comments() {
        let yaml = "# 🐈\r\nrules:\r\n  - MATCH,DIRECT # DIRECT\r\n";
        let args = json!({"position":1,"line":3,"text":"MATCH,DIRECT","target":"REJECT"});
        assert_eq!(
            location(yaml, &args).unwrap(),
            yaml.replacen("MATCH,DIRECT", "MATCH,REJECT", 1)
        );
        assert!(location(&format!("\n{yaml}"), &args).is_err());
    }
    #[test]
    fn same_kernel_uses_surge_prefix_and_reports_dns_need() {
        let yaml = "rules:\n  - IP-CIDR,192.0.2.0/24,REJECT\n  - MATCH,DIRECT";
        let root = tempfile::tempdir().unwrap();
        let module = json!([{"id":"2134b7db-6635-4e60-8f57-328368f49740","source":"[Rule]\nDOMAIN,api.test,REJECT","allowPolicy":true,"enabled":true}]);
        let args = json!({"batch":{"cases":[{"destination":"api.test","network":"TCP"},{"destination":"other.test","network":"TCP"}],"trace":true},"modules":module.to_string()});
        let result = simulate(yaml, &args, root.path()).unwrap();
        assert_eq!(result[0]["match"]["module"], true);
        assert_eq!(result[1]["issues"][0]["reason"], "dns");
        assert_eq!(result[1]["match"]["line"], 3);
    }
}
