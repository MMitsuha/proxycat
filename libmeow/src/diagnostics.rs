//! Reuse the kernel rule objects for local simulation. Keep locations in the
//! submitted YAML, not an intermediate serialized RawConfig.
use anyhow::{bail, ensure, Context, Result};
use meow_common::{
    AdapterType, ConnType, Metadata, Network, Rule, RuleMatchHelper, RuleType, TargetCheck,
    TargetProbe,
};
use meow_rules::sub_rule_cond::{parse_cond, parse_sub_rule_reference};
use serde::{
    de::{IgnoredAny, MapAccess, Visitor},
    Deserialize, Deserializer,
};
use serde_json::{json, Value};
use serde_saphyr::Spanned;
use std::{
    collections::{BTreeMap, HashMap, HashSet},
    net::IpAddr,
    ops::Range,
    path::Path,
    sync::Arc,
};

#[derive(Default)]
struct Document {
    keys: Vec<Spanned<String>>,
    providers: BTreeMap<String, IgnoredAny>,
    rules: Vec<Spanned<String>>,
    sub_rules: BTreeMap<String, Vec<Spanned<String>>>,
    proxies: Vec<Spanned<Named>>,
    proxy_groups: Vec<Spanned<Named>>,
}
// Collect key spans during the same walk as rule spans. A quoted key,
// a flow map and a block map all use the same source coordinates.
impl<'de> Deserialize<'de> for Document {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> std::result::Result<Self, D::Error> {
        struct Top;
        impl<'de> Visitor<'de> for Top {
            type Value = Document;
            fn expecting(&self, f: &mut std::fmt::Formatter) -> std::fmt::Result {
                f.write_str("a profile mapping")
            }
            fn visit_map<M: MapAccess<'de>>(
                self,
                mut map: M,
            ) -> std::result::Result<Document, M::Error> {
                let mut doc = Document::default();
                while let Some(key) = map.next_key::<Spanned<String>>()? {
                    match key.value.as_str() {
                        "rules" => doc.rules = map.next_value::<Option<_>>()?.unwrap_or_default(),
                        "sub-rules" => {
                            doc.sub_rules = map.next_value::<Option<_>>()?.unwrap_or_default()
                        }
                        "proxies" => {
                            doc.proxies = map.next_value::<Option<_>>()?.unwrap_or_default()
                        }
                        "proxy-groups" => {
                            doc.proxy_groups = map.next_value::<Option<_>>()?.unwrap_or_default()
                        }
                        "rule-providers" => {
                            doc.providers = map.next_value::<Option<_>>()?.unwrap_or_default()
                        }
                        _ => {
                            map.next_value::<IgnoredAny>()?;
                        }
                    }
                    doc.keys.push(key);
                }
                Ok(doc)
            }
        }
        deserializer.deserialize_map(Top)
    }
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
    crate::profile::read_yaml(yaml)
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
// Parse only the syntax when editing. Empty indexes and declared set
// names give the kernel its required context without reading databases,
// opening providers or changing global validation mode.
pub(crate) struct RuleSyntax {
    context: meow_rules::ParserContext,
    providers: meow_rules::RuleSets,
}
pub(crate) struct Reference {
    pub block: Option<String>,
    pub policy: Option<Range<usize>>,
}
impl RuleSyntax {
    pub fn new<'a>(names: impl Iterator<Item = &'a String>) -> Self {
        let set: Arc<dyn meow_rules::RuleSet> =
            Arc::new(meow_rules::DomainRuleSet::from_entries(&[]));
        Self {
            context: meow_rules::ParserContext {
                geoip: Some(Arc::default()),
                asn: Some(Arc::default()),
                geosite: None,
            },
            providers: names.map(|name| (name.clone(), Arc::clone(&set))).collect(),
        }
    }

    pub fn reference(&self, text: &str) -> Result<Reference> {
        let mut block = None;
        let (offset, adapter) = if let Some(sub) =
            parse_sub_rule_reference(text).map_err(anyhow::Error::msg)?
        {
            if let Some(cond) = sub.cond {
                parse_cond(&cond)
                    .map_err(anyhow::Error::msg)?
                    .build(&self.context, &self.providers)
                    .map_err(anyhow::Error::msg)?;
            }
            block = Some(sub.name);
            let Some(fallback) = sub.fallback else {
                return Ok(Reference {
                    block,
                    policy: None,
                });
            };
            (text.rfind(',').context("Missing fallback")?, fallback)
        } else {
            let rule =
                meow_rules::parse_rule_with_rule_sets(text.trim(), &self.context, &self.providers)
                    .map_err(anyhow::Error::msg)?;
            let offset = match rule.rule_type() {
                RuleType::Match => text.find(','),
                RuleType::And
                | RuleType::Or
                | RuleType::Not
                | RuleType::DomainRegex
                | RuleType::ProcessNameRegex
                | RuleType::ProcessPathRegex => text.rfind(','),
                _ => text.match_indices(',').nth(1).map(|(index, _)| index),
            }
            .context("Missing policy")?;
            (offset, rule.adapter().to_owned())
        };
        let field = text[offset + 1..]
            .split(',')
            .next()
            .context("Missing policy")?;
        ensure!(
            !adapter.is_empty() && field.trim() == adapter,
            "Ambiguous policy location"
        );
        let start = offset + 1 + field.len() - field.trim_start().len();
        Ok(Reference {
            block,
            policy: Some(start..start + adapter.len()),
        })
    }

    pub fn replace(&self, text: &str, span: Range<usize>, replacement: &str) -> Result<String> {
        let mut updated = text.to_owned();
        updated.replace_range(span, replacement);
        let actual = self
            .reference(&updated)?
            .policy
            .context("Missing replacement policy")?;
        ensure!(
            &updated[actual] == replacement,
            "Replacement changes rule syntax"
        );
        Ok(updated)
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
    let syntax = RuleSyntax::new(doc.providers.keys());
    let span = syntax.reference(text)?.policy;
    let policy = span.clone().map(|range| &text[range]).unwrap_or_default();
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
    let span = span.context("Edit this rule in YAML")?;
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
    let next = syntax.replace(text, span, replacement)?;
    let mut patched = yaml.to_owned();
    patched.replace_range(offset + quote..offset + quote + text.len(), &next);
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
    let syntax = RuleSyntax::new(doc.providers.keys());
    for (index, entries) in std::iter::once(&doc.rules)
        .chain(doc.sub_rules.values())
        .enumerate()
    {
        let mut prior = HashMap::new();
        let mut fallback = None;
        for row in entries {
            let text = row.value.trim();
            if text.is_empty() || text.starts_with('#') {
                continue;
            }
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
            if kind == "RULE-SET" {
                let p = text.split(',').nth(1).unwrap_or_default().trim();
                if !raw
                    .rule_providers
                    .as_ref()
                    .is_some_and(|m| m.contains_key(p))
                {
                    out.push(finding("missingProvider", line, p));
                    continue;
                }
            }
            let Ok(reference) = syntax.reference(text) else {
                out.push(finding("invalidRule", line, ""));
                continue;
            };
            if let Some(name) = reference.block {
                if !doc.sub_rules.contains_key(&name) {
                    out.push(finding("missingSubRule", line, &name));
                }
            }
            if let Some(span) = reference.policy {
                let policy = &text[span];
                used.insert(policy);
                if !names.contains(&policy) {
                    out.push(finding("missingTarget", line, policy));
                }
                if kind == "MATCH" && policy != "PASS" && (policy != "PASS-RULE" || index == 0) {
                    fallback = Some(line);
                }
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
    for item in &doc.keys {
        let key = item.value.as_str();
        let n = item.referenced.line();
        match key {
            "external-controller"
            | "external-controller-tls"
            | "external-controller-unix"
            | "external-controller-pipe"
            | "external-ui"
            | "external-ui-name"
            | "external-ui-url"
            | "secret" => out.push(finding("controller", n, key)),
            "proxycat-ios-route-mode" if scoped => out.push(finding("scopedRoutes", n, key)),
            "tun" if !scoped => out.push(finding("managedTunnel", n, key)),
            "log-level" if raw.log_level.as_deref() != Some(*level) => {
                out.push(json!({"code":"override","subject":key,"line":n,"value":level}));
            }
            "dns"
                if raw
                    .dns
                    .as_ref()
                    .and_then(|v| v.enhanced_mode.as_deref())
                    .is_some_and(|s| s != "redir-host") =>
            {
                out.push(json!({"code":"override","subject":"dns.enhanced-mode","line":n,"value":"redir-host"}));
            }
            _ => {}
        }
    }
    if let Err(err) = crate::profile::parse(yaml, &Default::default(), cfg!(target_os = "ios")) {
        let line_of = |key: &str| {
            doc.keys
                .iter()
                .find(|item| item.value.eq_ignore_ascii_case(key))
                .map_or(0, |item| item.referenced.line())
        };
        match err.downcast_ref::<crate::profile::ParseError>() {
            Some(crate::profile::ParseError::ScopedRoutesUnsupported) => {
                if !out.iter().any(|v| v["code"] == "scopedRoutes") {
                    out.push(finding(
                        "scopedRoutes",
                        line_of("proxycat-ios-route-mode"),
                        "proxycat-ios-route-mode",
                    ));
                }
            }
            Some(crate::profile::ParseError::InvalidRoutes(subject, _)) => {
                out.push(finding("invalidRoutes", line_of(subject), subject));
            }
            Some(crate::profile::ParseError::ReservedKey(key)) => {
                out.push(finding("invalidDefinition", line_of(key), key));
            }
            Some(crate::profile::ParseError::ProviderPath(section, _)) => {
                out.push(finding("invalidDefinition", line_of(section), section));
            }
            Some(crate::profile::ParseError::Subscriptions) => {
                out.push(finding(
                    "invalidDefinition",
                    line_of("subscriptions"),
                    "subscriptions",
                ));
            }
            Some(crate::profile::ParseError::Yaml(_)) | None => {
                out.push(finding("invalidYAML", 0, ""));
            }
        }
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
    checks: &'a crate::profile::ProviderChecks,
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
// A missing file yields an empty index/set in offline mode, while a
// corrupt local file aborts the whole rebuild. For simulation only, send
// the latter through the same missing-file path so the real rules and
// earlier deterministic hits survive. Never alter the stored profile,
// touch the cache, weaken strict parsing or retry a configuration error.
fn simulation_config(
    raw: &mut meow_config::raw::RawConfig,
    home: &Path,
) -> Result<(meow_config::RebuildResult, crate::profile::ProviderChecks)> {
    crate::offline(|| {
        let build = |config: &meow_config::raw::RawConfig| {
            let built = meow_config::rebuild_from_raw_with_cache_dir(config, Some(home), None)?;
            let checks = crate::profile::ProviderChecks::rebuilt(config, &built, home);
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
                let syntax = RuleSyntax::new(std::iter::empty());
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
                        &syntax.context,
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

fn simulate(yaml: &str, args: &Value, root: &Path) -> Result<Value> {
    let q = &args["batch"];
    let cases = q["cases"].as_array().context("Missing cases")?;
    let doc = document(yaml)?;
    let (mut raw, _) = crate::profile::parse(yaml, &Default::default(), cfg!(target_os = "ios"))?;
    let mode = raw.mode.as_deref().unwrap_or("rule").to_ascii_lowercase();
    let modules = args["modules"].as_str().unwrap_or_default();
    let prefix = crate::surge::rule_lines(
        modules.as_bytes(),
        q["profileID"].as_str().unwrap_or_default(),
    )?;
    let lines: Vec<_> = prefix.iter().map(|v| v.2.clone()).collect();
    let extra =
        meow_config::rule_parser::parse_rules(&lines, &meow_rules::ParserContext::empty(), true)?;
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

    #[test]
    fn targets_follow_the_kernel_grammar() -> Result<()> {
        for (line, target, expected) in [
            ("DOMAIN,example.org,src", "src", "DOMAIN,example.org,REJECT"),
            ("MATCH,no-drop", "no-drop", "MATCH,REJECT"),
            (
                "IP-CIDR,192.0.2.0/24, no-resolve ,src,no-resolve",
                "no-resolve",
                "IP-CIDR,192.0.2.0/24, REJECT ,src,no-resolve",
            ),
            (
                "DOMAIN-REGEX,^a{1,2}$,src",
                "src",
                "DOMAIN-REGEX,^a{1,2}$,REJECT",
            ),
            (
                "PROCESS-PATH-REGEX,a,b,no-resolve",
                "no-resolve",
                "PROCESS-PATH-REGEX,a,b,REJECT",
            ),
            (
                "AND,((NETWORK,tcp),(DOMAIN,x)),src",
                "src",
                "AND,((NETWORK,tcp),(DOMAIN,x)),REJECT",
            ),
            (
                "SUB-RULE,(NETWORK,tcp),inner,src",
                "src",
                "SUB-RULE,(NETWORK,tcp),inner,REJECT",
            ),
            (
                "RULE-SET,src,no-drop,src",
                "no-drop",
                "RULE-SET,src,REJECT,src",
            ),
        ] {
            let yaml=format!("rules: ['{line}'] # keep\nproxy-providers: {{}}\nrule-providers: {{src: {{type: inline, behavior: domain, payload: [example.org]}}}}\nsub-rules: {{inner: ['MATCH,DIRECT']}}");
            let mut args = json!({"position":1,"line":1,"text":line});
            assert_eq!(location(&yaml, &args)?["policy"], target, "{line}");
            args["target"] = json!("REJECT");
            assert_eq!(location(&yaml, &args)?, yaml.replacen(line, expected, 1));
        }
        Ok(())
    }

    #[test]
    fn doctor_distinguishes_block_names_fallbacks_and_quoted_setting_keys() -> Result<()> {
        let src = r#"{"log-level": debug, 'secret': value, dns: {enhanced-mode: fake-ip},
        rules: ['SUB-RULE,(NETWORK,tcp),outer,Unknown'],
        sub-rules: {outer: ['SUB-RULE,(DOMAIN,x),nested,DIRECT'], nested: []}}"#;
        let findings = doctor(src, &json!({}))?;
        let findings = findings.as_array().unwrap();
        assert_eq!(findings.len(), 4, "{findings:?}");
        for subject in ["log-level", "secret", "dns.enhanced-mode"] {
            assert!(findings
                .iter()
                .any(|v| v["subject"] == subject && v["line"] == 1));
        }
        assert!(findings
            .iter()
            .any(|v| v["code"] == "missingTarget" && v["subject"] == "Unknown" && v["line"] == 2));
        assert!(
            doctor("rules: ['SUB-RULE,(NETWORK,tcp),lost,DIRECT']", &json!({}))?
                .as_array()
                .unwrap()
                .iter()
                .any(|v| v["code"] == "missingSubRule" && v["subject"] == "lost")
        );
        Ok(())
    }

    fn batch(host: &str) -> Value {
        json!({"batch":{"cases":[{"destination":host,"network":"TCP"}],"trace":true}})
    }

    #[test]
    fn unresolved_plain_subrule_cannot_win_through_its_trace() -> Result<()> {
        let tmp = tempfile::tempdir()?;
        let yaml="rules: ['SUB-RULE,block', 'MATCH,DIRECT']\nsub-rules:\n  block: ['DOMAIN,example.org,REJECT', 'IP-CIDR,192.0.2.0/24,REJECT']";
        let result = simulate(yaml, &batch("example.org"), tmp.path())?;
        assert_eq!(result[0]["policy"], "DIRECT");
        assert_eq!(result[0]["match"]["position"], 2);
        assert_eq!(result[0]["issues"][0]["reason"], "dns");
        assert_eq!(result[0]["trace"].as_array().unwrap().len(), 2);
        let mut resolved = batch("example.org");
        resolved["batch"]["resolvedIPs"] = json!(["192.0.2.4"]);
        let result = simulate(yaml, &resolved, tmp.path())?;
        assert_eq!(result[0]["match"]["scope"], "block");
        assert_eq!(result[0]["policy"], "REJECT");
        Ok(())
    }

    #[test]
    fn conditional_exhaustion_pass_rule_and_pass_use_kernel_verdicts() -> Result<()> {
        let tmp = tempfile::tempdir()?;
        let yaml="proxy-groups: [{name: selectPass, type: select, proxies: [PASS-RULE]}]\nrules: ['SUB-RULE,(NETWORK,tcp),block,REJECT','MATCH,DIRECT']\nsub-rules:\n  block: ['MATCH,selectPass','MATCH,PASS-RULE']";
        let result = simulate(yaml, &batch("example.org"), tmp.path())?;
        assert_eq!(result[0]["policy"], "REJECT");
        assert_eq!(result[0]["match"]["scope"], "");
        assert_eq!(result[0]["match"]["position"], 1);
        let nested = simulate(
            &yaml.replace("MATCH,PASS-RULE", "MATCH,DIRECT"),
            &batch("example.org"),
            tmp.path(),
        )?;
        assert_eq!(nested[0]["policy"], "DIRECT");
        assert_eq!(nested[0]["match"]["scope"], "block");
        assert_eq!(nested[0]["match"]["position"], 2);
        let pass = simulate(
            &yaml.replace("MATCH,PASS-RULE", "MATCH,PASS"),
            &batch("example.org"),
            tmp.path(),
        )?;
        assert_eq!(pass[0]["policy"], "DIRECT");
        assert_eq!(pass[0]["match"]["position"], 2);
        let root_pass = simulate(
            "rules: ['MATCH,PASS-RULE','MATCH,DIRECT']",
            &batch("example.org"),
            tmp.path(),
        )?;
        assert_eq!(root_pass[0]["policy"], "PASS-RULE");
        Ok(())
    }

    #[test]
    fn simulation_uses_the_installed_provider_not_just_its_registration() -> Result<()> {
        let dir = tempfile::tempdir()?;
        let work = dir.path().join("Working");
        std::fs::create_dir_all(work.join("rules"))?;
        let cache = work.join("rules/sites.yaml");
        for vehicle in ["http", "file"] {
            let yaml=format!("rule-providers:\n  sites: {{type: {vehicle}, behavior: domain, format: yaml, path: rules/sites.yaml, url: 'https://example.invalid/sites'}}\nrules:\n  - DOMAIN,early.example,DIRECT\n  - RULE-SET,sites,REJECT\n  - MATCH,DIRECT");
            for data in [
                None,
                Some("payload: ["),
                Some("payload: []"),
                Some("payload: [example.org]"),
            ] {
                if let Some(data) = data {
                    std::fs::write(&cache, data)?;
                } else {
                    let _ = std::fs::remove_file(&cache);
                }
                let result = simulate(&yaml, &batch("example.org"), dir.path())?;
                let row = &result[0];
                if data == Some("payload: [example.org]") {
                    assert_eq!(row["policy"], "REJECT");
                    assert_eq!(row["issues"], json!([]));
                    let miss = simulate(&yaml, &batch("absent.example"), dir.path())?;
                    assert_eq!(miss[0]["trace"][1]["reason"], "outsideSet");
                    assert_eq!(miss[0]["issues"], json!([]));
                } else {
                    assert_eq!(row["policy"], "DIRECT");
                    assert_eq!(
                        row["issues"][0]["reason"], "provider",
                        "{vehicle} {data:?} {row}"
                    );
                    assert_eq!(row["issues"][0]["rule"]["line"], 5);
                    let early = simulate(&yaml, &batch("early.example"), dir.path())?;
                    assert_eq!(early[0]["issues"], json!([]));
                }
            }
        }
        Ok(())
    }

    #[test]
    fn missing_and_corrupt_geo_resources_are_unverified() -> Result<()> {
        let dir = tempfile::tempdir()?;
        let work = dir.path().join("Working");
        std::fs::create_dir_all(&work)?;
        for (key, rule) in [
            ("mmdb", "GEOIP,US"),
            ("asn", "IP-ASN,12345"),
            ("geosite", "GEOSITE,test"),
        ] {
            let yaml = format!(
                "geodata: {{{key}-path: test-{key}}}\nrules: ['{rule},REJECT','MATCH,DIRECT']"
            );
            for corrupt in [false, true] {
                if corrupt {
                    std::fs::write(work.join(format!("test-{key}")), b"bad data")?;
                }
                let result = simulate(&yaml, &batch("192.0.2.2"), dir.path())?;
                assert_eq!(result[0]["issues"][0]["reason"], "geo", "{key} {result}");
                assert_eq!(result[0]["issues"][0]["rule"]["line"], 2);
            }
        }
        // One V2Ray GeoSite entry for category test and exact domain example.org.
        std::fs::write(
            work.join("test-geosite"),
            b"\x0a\x17\x0a\x04test\x12\x0f\x08\x03\x12\x0bexample.org",
        )?;
        let yaml =
            "geodata: {geosite-path: test-geosite}\nrules: ['GEOSITE,test,REJECT','MATCH,DIRECT']";
        let hit = simulate(yaml, &batch("example.org"), dir.path())?;
        assert_eq!(hit[0]["policy"], "REJECT");
        assert_eq!(hit[0]["issues"], json!([]));
        let miss = simulate(yaml, &batch("other.example"), dir.path())?;
        assert_eq!(miss[0]["issues"], json!([]));
        Ok(())
    }

    #[test]
    fn nested_conditions_propagate_missing_resources_only_when_reached() -> Result<()> {
        let tmp = tempfile::tempdir()?;
        let yaml="geodata: {mmdb-path: missing.mmdb}\nrules: ['SUB-RULE,(NETWORK,tcp),nested,DIRECT','MATCH,REJECT']\nsub-rules:\n  nested: ['NOT,((GEOIP,US)),REJECT']";
        let hit = simulate(yaml, &batch("192.0.2.2"), tmp.path())?;
        assert_eq!(hit[0]["issues"][0]["reason"], "geo");
        assert_eq!(hit[0]["issues"][0]["rule"]["scope"], "nested");
        let miss = simulate(
            &yaml.replace("NETWORK,tcp", "NETWORK,udp"),
            &batch("192.0.2.2"),
            tmp.path(),
        )?;
        assert_eq!(miss[0]["issues"], json!([]));
        assert_eq!(miss[0]["match"]["position"], 2);
        let gate="geodata: {mmdb-path: missing.mmdb}\nrules: ['SUB-RULE,(!(GEOIP,US)),nested,DIRECT']\nsub-rules:\n  nested: ['MATCH,REJECT']";
        let gated = simulate(gate, &batch("192.0.2.2"), tmp.path())?;
        assert_eq!(gated[0]["issues"][0]["rule"]["scope"], "");
        assert_eq!(gated[0]["issues"][0]["reason"], "geo");
        let invalid="rule-providers: {sites: {type: file, behavior: domain, path: data, format: bogus}}\nrules: ['RULE-SET,sites,DIRECT']";
        assert!(simulate(invalid, &batch("example.org"), tmp.path()).is_err());
        Ok(())
    }

    #[test]
    fn bundled_country_and_asn_indexes_resolve_when_installed() -> Result<()> {
        // The Geo bundle is generated and absent in a source-only checkout.
        let source = Path::new(env!("CARGO_MANIFEST_DIR")).join("../BundledAssets/geo");
        if !source.join("country.mmdb").is_file() || !source.join("ASN.mmdb").is_file() {
            return Ok(());
        }
        let dir = tempfile::tempdir()?;
        let work = dir.path().join("Working");
        std::fs::create_dir_all(&work)?;
        for file in ["country.mmdb", "ASN.mmdb"] {
            std::fs::copy(source.join(file), work.join(file))?;
        }
        // The two databases are updated independently. Use their direct
        // lookups as the oracle instead of hard-coding an anycast location.
        use maxminddb::{PathElement::Key, Reader};
        let country = Reader::from_source(std::fs::read(work.join("country.mmdb"))?)?;
        let asns = Reader::from_source(std::fs::read(work.join("ASN.mmdb"))?)?;
        let mut verified = false;
        for ip in ["8.8.8.8", "1.1.1.1", "9.9.9.9", "223.5.5.5"] {
            let country = country
                .lookup(ip.parse()?)?
                .decode_path::<&str>(&[Key("country"), Key("iso_code")])?;
            let asn = asns
                .lookup(ip.parse()?)?
                .decode_path::<u32>(&[Key("autonomous_system_number")])?;
            let (Some(country), Some(asn)) = (country, asn) else {
                continue;
            };
            let yaml=format!("geodata: {{mmdb-path: country.mmdb, asn-path: ASN.mmdb}}\nrules: ['AND,((GEOIP,{country}),(IP-ASN,{asn})),REJECT', 'MATCH,DIRECT']");
            let result = simulate(&yaml, &batch(ip), dir.path())?;
            assert_eq!(result[0]["issues"], json!([]));
            assert_eq!(
                result[0]["policy"], "REJECT",
                "{ip} {country} {asn}: {result}"
            );
            let classical = format!(
                r#"geodata: {{mmdb-path: country.mmdb, asn-path: ASN.mmdb}}
rule-providers:
  locations: {{type: inline, behavior: classical, payload: ['AND,((GEOIP,{country}),(IP-ASN,{asn}))']}}
rules: ['RULE-SET,locations,REJECT','MATCH,DIRECT']"#
            );
            let provider = simulate(&classical, &batch(ip), dir.path())?;
            assert_eq!(provider[0]["issues"], json!([]));
            assert_eq!(provider[0]["policy"], "REJECT");
            verified = true;
            break;
        }
        assert!(
            verified,
            "No shared sample address in GeoIP and ASN databases"
        );
        Ok(())
    }

    #[test]
    fn classical_geo_predicates_require_their_own_loaded_category() -> Result<()> {
        let temp = tempfile::tempdir()?;
        let work = temp.path().join("Working");
        std::fs::create_dir_all(work.join("rule-providers"))?;
        let db = work.join("categories.dat");
        let cache = work.join("rule-providers/sites.yaml");
        let valid = b"\x0a\x17\x0a\x04test\x12\x0f\x08\x03\x12\x0bexample.org";
        for (vehicle, payload) in [
            ("type: inline, payload: ['GEOSITE,test']", ""),
            (
                "type: file, path: rule-providers/sites.yaml",
                "payload: ['GEOSITE,test']",
            ),
            (
                "type: http, url: 'https://example.invalid/sites'",
                "payload: ['GEOSITE,test']",
            ),
            (
                "type: http, format: text, url: 'https://example.invalid/sites'",
                "# rules\nAND,((NETWORK,tcp),(GEOSITE,test))\n",
            ),
            (
                "type: inline, payload: ['and,((NETWORK,tcp),(GEOSITE,test))']",
                "",
            ),
            (
                "type: file, path: rule-providers/sites.yaml",
                "payload: ['oR,((NETWORK,udp),(GeoSite,test))']",
            ),
            (
                "type: http, url: 'https://example.invalid/sites'",
                "payload: ['NoT,((not,((GEOSITE,test))))']",
            ),
            (
                "type: http, format: text, url: 'https://example.invalid/sites'",
                "aNd,((NETWORK,tcp),(Or,((NETWORK,udp),(GeoSite,test))))\n",
            ),
        ] {
            let yaml=format!("geodata: {{geosite-path: categories.dat}}\nrule-providers:\n  sites: {{behavior: classical, {vehicle}}}\nrules: ['RULE-SET,sites,REJECT','MATCH,DIRECT']");
            if !payload.is_empty() {
                std::fs::write(&cache, payload)?;
            }
            for contents in [None, Some(&b"bad data"[..]), Some(&valid[..])] {
                if let Some(data) = contents {
                    std::fs::write(&db, data)?;
                } else if db.exists() {
                    std::fs::remove_file(&db)?;
                }
                let hit = simulate(&yaml, &batch("example.org"), temp.path())?;
                let miss = simulate(&yaml, &batch("other.example"), temp.path())?;
                if contents == Some(&valid[..]) {
                    assert_eq!(hit[0]["policy"], "REJECT", "{vehicle}: {hit}");
                    assert_eq!(hit[0]["issues"], json!([]));
                    assert_eq!(miss[0]["policy"], "DIRECT");
                    assert_eq!(miss[0]["issues"], json!([]));
                } else {
                    for result in [hit, miss] {
                        assert_eq!(result[0]["policy"], "DIRECT");
                        assert_eq!(
                            result[0]["issues"][0]["reason"], "geo",
                            "{vehicle}: {result}"
                        );
                        assert_eq!(result[0]["issues"][0]["rule"]["position"], 1);
                    }
                }
                let raw = crate::profile::parse(&yaml, &Default::default(), false)?.0;
                let cfg = crate::offline(|| {
                    crate::runtime().block_on(meow_config::build_config(raw.clone(), Some(&work)))
                })?;
                let rebuilt = crate::offline(|| {
                    meow_config::rebuild_from_raw_with_cache_dir(&raw, Some(&work), None)
                })?;
                assert_eq!(cfg.rule_providers["sites"].rule_count(), 1);
                let ready = contents == Some(&valid[..]);
                assert_eq!(
                    crate::profile::targets(
                        &cfg.proxies,
                        &cfg.rules,
                        &cfg.sub_rules,
                        &crate::profile::ProviderChecks::startup(&cfg, &work, &Default::default())
                    )
                    .is_ok(),
                    ready,
                    "startup {vehicle}"
                );
                assert_eq!(
                    crate::profile::targets(
                        &rebuilt.proxies,
                        &rebuilt.rules,
                        &rebuilt.sub_rules,
                        &crate::profile::ProviderChecks::rebuilt(&raw, &rebuilt, &work)
                    )
                    .is_ok(),
                    ready,
                    "reload {vehicle}"
                );
            }
        }
        Ok(())
    }

    #[test]
    fn classical_issues_follow_only_reached_providers_and_do_not_scan_regex_text() -> Result<()> {
        let temp = tempfile::tempdir()?;
        let source = r#"geodata: {geosite-path: absent.dat}
rule-providers:
  literal: {type: inline, behavior: classical, payload: ['DOMAIN-REGEX,^(GEOSITE,test|example[.]org)$']}
  geo: {type: inline, behavior: classical, payload: ['GEOSITE,test']}
rules:
  - RULE-SET,literal,DIRECT
  - SUB-RULE,(NETWORK,tcp),nested,DIRECT
sub-rules:
  nested: ['AND,((NETWORK,tcp),(RULE-SET,geo)),REJECT']
"#;
        let early = simulate(source, &batch("example.org"), temp.path())?;
        assert_eq!(early[0]["match"]["position"], 1);
        assert_eq!(early[0]["issues"], json!([]));
        let late = simulate(source, &batch("other.example"), temp.path())?;
        assert_eq!(late[0]["issues"][0]["reason"], "geo");
        assert_eq!(late[0]["issues"][0]["rule"]["scope"], "nested");
        Ok(())
    }

    #[test]
    fn classical_geo_checks_do_not_mix_valid_and_unavailable_providers() -> Result<()> {
        let temp = tempfile::tempdir()?;
        let work = temp.path().join("Working");
        std::fs::create_dir_all(&work)?;
        std::fs::write(
            work.join("categories.dat"),
            b"\x0a\x17\x0a\x04test\x12\x0f\x08\x03\x12\x0bexample.org",
        )?;
        let source = r#"geodata: {geosite-path: categories.dat, mmdb-path: absent-country, asn-path: absent-asn}
rule-providers:
  good: {type: inline, behavior: classical, payload: ['GEOSITE,test']}
  missing: {type: inline, behavior: classical, payload: ['GEOSITE,unavailable']}
  country: {type: inline, behavior: classical, payload: ['GEOIP,US,no-resolve']}
  asn: {type: inline, behavior: classical, payload: ['SRC-IP-ASN,15169']}
rules:
  - RULE-SET,good,REJECT
  - RULE-SET,missing,DIRECT
  - RULE-SET,country,REJECT
  - RULE-SET,asn,DIRECT
  - MATCH,DIRECT
"#;
        let early = simulate(source, &batch("example.org"), temp.path())?;
        assert_eq!(early[0]["policy"], "REJECT");
        assert_eq!(early[0]["issues"], json!([]));
        let hit = simulate(source, &batch("192.0.2.4"), temp.path())?;
        let issues = hit[0]["issues"].as_array().unwrap();
        assert_eq!(issues.len(), 3, "{hit}");
        for (i, issue) in issues.iter().enumerate() {
            assert_eq!(issue["rule"]["position"], i + 2);
            assert_eq!(issue["reason"], "geo");
        }
        Ok(())
    }

    #[test]
    fn classical_mrs_requires_a_loaded_geo_index_even_when_the_file_exists() -> Result<()> {
        use meow_rules::mrs_parser::{write_ruleset_mrs, TYPE_CLASSICAL};
        let temp = tempfile::tempdir()?;
        let work = temp.path().join("Working");
        std::fs::create_dir_all(&work)?;
        std::fs::write(
            work.join("sites.mrs"),
            write_ruleset_mrs(TYPE_CLASSICAL, &["GEOSITE,test"])?,
        )?;
        std::fs::write(
            work.join("categories.dat"),
            b"\x0a\x17\x0a\x04test\x12\x0f\x08\x03\x12\x0bexample.org",
        )?;
        let yaml = r#"geodata: {geosite-path: categories.dat}
rule-providers:
  sites: {type: file, behavior: classical, format: mrs, path: sites.mrs}
rules: ['RULE-SET,sites,REJECT','MATCH,DIRECT']"#;
        let absent = simulate(yaml, &batch("example.org"), temp.path())?;
        assert_eq!(absent[0]["issues"][0]["reason"], "geo", "{absent}");
        let loaded = simulate(
            &yaml.replace("'MATCH,DIRECT'", "'GEOSITE,test,DIRECT','MATCH,DIRECT'"),
            &batch("example.org"),
            temp.path(),
        )?;
        assert_eq!(loaded[0]["policy"], "REJECT");
        assert_eq!(loaded[0]["issues"], json!([]));
        Ok(())
    }

    #[test]
    fn doctor_classifies_parse_errors_and_platform_scoped_routes() -> Result<()> {
        let valid_codes = [
            "invalidYAML",
            "invalidDefinition",
            "duplicateName",
            "missingTarget",
            "missingProvider",
            "missingSubRule",
            "invalidRule",
            "duplicateRule",
            "shadowedRule",
            "unusedNode",
            "unusedGroup",
            "override",
            "controller",
            "managedTunnel",
            "invalidRoutes",
            "scopedRoutes",
            "ignoredRoute",
        ];
        for (yaml, expected_code, expected_subject) in [
            ("mitm: null\nrules: ['MATCH,DIRECT']", "invalidDefinition", "mitm"),
            ("module: []\nrules: ['MATCH,DIRECT']", "invalidDefinition", "module"),
            ("script: []\nrules: ['MATCH,DIRECT']", "invalidDefinition", "script"),
            (
                "base: &b {mitm: null}\n<<: *b\nrules: ['MATCH,DIRECT']",
                "invalidDefinition",
                "mitm",
            ),
            (
                "proxy-providers: {p: {type: http, url: 'https://example.test/p', path: '../escape'}}\nrules: ['MATCH,DIRECT']",
                "invalidDefinition",
                "proxy-providers",
            ),
            (
                "rule-providers: {r: {type: http, behavior: domain, url: 'https://example.test/r', path: 'ui/x.js'}}\nrules: ['MATCH,DIRECT']",
                "invalidDefinition",
                "rule-providers",
            ),
            (
                "geodata: {mmdb-path: ui/evil.js}\nrules: ['MATCH,DIRECT']",
                "invalidDefinition",
                "geodata",
            ),
            (
                "subscriptions: [{name: s, url: 'https://example.test/s'}]\nrules: ['MATCH,DIRECT']",
                "invalidDefinition",
                "subscriptions",
            ),
            ("tun: {dns-mode: bogus}\nrules: ['MATCH,DIRECT']", "invalidRoutes", "tun"),
            (
                "proxycat-ios-route-mode: bogus\nrules: ['MATCH,DIRECT']",
                "invalidRoutes",
                "proxycat-ios-route-mode",
            ),
        ] {
            let findings = doctor(yaml, &json!({}))?;
            let list = findings.as_array().unwrap();
            assert!(
                list.iter()
                    .all(|f| valid_codes.contains(&f["code"].as_str().unwrap_or_default())),
                "{yaml}: {list:?}"
            );
            assert!(
                list.iter()
                    .any(|f| f["code"] == expected_code && f["subject"] == expected_subject),
                "{yaml}: {list:?}"
            );
            if expected_code != "invalidRoutes" {
                assert!(
                    !list.iter().any(|f| f["code"] == "invalidRoutes"),
                    "{yaml} misclassified as invalidRoutes: {list:?}"
                );
            }
        }

        // Valid scoped iOS routes should emit ONLY scopedRoutes (no duplicate or invalidRoutes).
        let scoped = doctor(
            "proxycat-ios-route-mode: profile\ntun: {route-address: [192.0.2.1/32]}",
            &json!({}),
        )?;
        let codes: Vec<_> = scoped
            .as_array()
            .unwrap()
            .iter()
            .map(|f| f["code"].as_str().unwrap())
            .collect();
        assert_eq!(codes, vec!["scopedRoutes"]);
        Ok(())
    }
}
