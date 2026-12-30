//! A catalog only orders original Surge sources and records device-local
//! grants. No translated rule or generated signing identity is serialized.
use crate::identity;
use anyhow::{bail, ensure, Context, Result};
use meow_common::{conn::HttpsPolicy, Rule};
use meow_http::PolicyBuilder;
use meow_module::{HttpsSection, Module};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::{
    collections::{BTreeMap, HashSet},
    path::Path,
    sync::Arc,
};

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Record {
    id: String,
    #[serde(rename = "profileID")]
    profile: Option<String>,
    enabled: bool,
    source: String,
    #[serde(default)]
    url: String,
    #[serde(default)]
    values: BTreeMap<String, String>,
    #[serde(default)]
    allow_policy: bool,
    #[serde(rename = "allowHTTPS", default)]
    allow_https: bool,
    #[serde(default)]
    ca_fingerprint: String,
}

#[derive(Default, Serialize)]
pub struct Review {
    name: String,
    description: String,
    arguments: BTreeMap<String, String>,
    hosts: Vec<String>,
    headers: Vec<String>,
    rules: Vec<String>,
    #[serde(rename = "needsHTTPS")]
    needs_https: bool,
}
#[derive(Default)]
struct Candidate {
    review: Review,
    policy: PolicyBuilder,
    fingerprint: Option<String>,
    expanded: usize,
    origins: Vec<(String, usize)>,
}
fn parse(source: &str, values: &BTreeMap<String, String>) -> Result<Module> {
    ensure!(
        !source.is_empty() && source.len() <= 2 << 20,
        "Expected a Surge module up to 2 MiB"
    );
    let m = meow_module::parse(source, values, std::env::consts::OS)?;
    ensure!(!m.platform_mismatch, "This module targets another platform");
    if let Some((line, name)) = m.ignored_sections.first() {
        bail!("Line {line}: unsupported Surge section [{name}]");
    }
    if let Some(script) = m.scripts.first() {
        bail!(
            "Line {}: script execution is unavailable in this build",
            script.line
        );
    }
    ensure!(
        !m.rules.is_empty() || !m.https.is_empty(),
        "No active Surge rules"
    );
    Ok(m)
}
impl Candidate {
    fn add(&mut self, module: Module, record: Option<&Record>) -> Result<()> {
        if let Some(r) = record {
            ensure!(
                module.rules.is_empty() || r.allow_policy,
                "Routing permission required"
            );
            if !module.https.is_empty() {
                ensure!(r.allow_https, "HTTPS permission required");
                if let Some(previous) = &self.fingerprint {
                    ensure!(
                        *previous == r.ca_fingerprint,
                        "Conflicting local certificate approvals"
                    );
                }
                self.fingerprint = Some(r.ca_fingerprint.clone());
            }
        }
        self.policy.extend(&module.https)?;
        let review = &mut self.review;
        if record.is_none() {
            review.name = module.metadata.get("name").cloned().unwrap_or_default();
            review.description = module.metadata.get("desc").cloned().unwrap_or_default();
            if let Some(defaults) = module.metadata.get("arguments") {
                for item in defaults.split(',') {
                    let (key, value) = item.split_once(':').unwrap_or((item, ""));
                    review
                        .arguments
                        .insert(key.trim().into(), value.trim().into());
                }
            }
        }
        for line in module.https {
            self.expanded += line.value.len();
            review.needs_https = true;
            match line.section {
                HttpsSection::Mitm => review.hosts.push(line.value),
                HttpsSection::HeaderRewrite => {
                    // PolicyBuilder compiles the final set on build(). Also
                    // reject malformed expressions when previewing without a CA.
                    let mut tokens = line.value.split_whitespace();
                    let url = match tokens.next() {
                        Some("http-request" | "http-response") => tokens.next(),
                        v => v,
                    };
                    regex::RegexBuilder::new(url.context("Missing header URL")?)
                        .size_limit(2 << 20)
                        .build()
                        .map_err(|_| anyhow::anyhow!("Line {}: invalid URL pattern", line.line))?;
                    review.headers.push(line.value)
                }
            }
        }
        for line in module.rules {
            self.expanded += line.translated.len();
            self.origins
                .push((record.map(|r| r.id.clone()).unwrap_or_default(), line.line));
            review.rules.push(line.translated);
        }
        ensure!(
            self.expanded <= 8 << 20 && review.rules.len() <= 4096,
            "Combined Surge policy is too large"
        );
        Ok(())
    }
    fn prefix(&self) -> Result<Vec<Box<dyn Rule>>> {
        meow_config::rule_parser::parse_rules(
            &self.review.rules,
            &meow_rules::ParserContext::empty(),
            true,
        )
    }
}
fn candidate(bytes: &[u8], profile: &str) -> Result<Candidate> {
    ensure!(bytes.len() <= 8 << 20, "Module catalog too large");
    let records: Vec<Record> = serde_json::from_slice(bytes).context("Invalid Surge catalog")?;
    ensure!(records.len() <= 128, "Too many modules");
    let mut ids = HashSet::new();
    let mut urls = HashSet::new();
    for r in &records {
        ensure!(
            ids.insert(uuid::Uuid::parse_str(&r.id)?),
            "Duplicate module ID"
        );
        if let Some(id) = &r.profile {
            uuid::Uuid::parse_str(id)?;
        }
        if !r.url.is_empty() {
            let url = url::Url::parse(&r.url)?;
            ensure!(
                url.scheme() == "https"
                    && url.host().is_some()
                    && url.username().is_empty()
                    && url.password().is_none(),
                "Expected an HTTPS module URL without credentials"
            );
            ensure!(urls.insert((&r.profile, url)), "Duplicate module source");
        }
    }
    let mut result = Candidate::default();
    let active = records.iter().filter(|r| r.enabled);
    for record in active
        .clone()
        .filter(|r| r.profile.is_none())
        .chain(active.filter(|r| {
            r.profile
                .as_ref()
                .is_some_and(|id| id.eq_ignore_ascii_case(profile))
        }))
    {
        let m = parse(&record.source, &record.values)?;
        result.add(m, Some(record))?;
    }
    Ok(result)
}

// Reuse the same module order and argument expansion in offline rule tests.
pub fn rule_lines(bytes: &[u8], profile: &str) -> Result<Vec<(String, usize, String)>> {
    if bytes.is_empty() {
        return Ok(vec![]);
    }
    let c = candidate(bytes, profile)?;
    Ok(c.origins
        .into_iter()
        .zip(c.review.rules)
        .map(|((id, line), text)| (id, line, text))
        .collect())
}

pub fn apply(
    root: &Path,
    bytes: &[u8],
    profile: &str,
    proxies: &std::collections::HashMap<smol_str::SmolStr, Arc<dyn meow_common::Proxy>>,
    rules: &mut Vec<Box<dyn Rule>>,
) -> Result<HttpsPolicy> {
    let c = candidate(bytes, profile)?;
    let mut prefix = c.prefix()?;
    for r in &prefix {
        ensure!(
            proxies.contains_key(r.adapter()),
            "Missing Surge rule policy: {}",
            r.adapter()
        );
    }
    let https = if let Some(expected) = c.fingerprint {
        let ca = identity::authority(root)?;
        ensure!(
            expected == identity::fingerprint(&ca)?,
            "Review the local certificate before enabling HTTPS"
        );
        c.policy.build(ca)?
    } else {
        None
    };
    if !prefix.is_empty() {
        prefix.append(rules);
        *rules = prefix;
    }
    Ok(https)
}

pub fn dispatch(op: &str, args: &Value, root: &Path) -> Result<Value> {
    match op {
        "surge.identity" => identity::identity(root, args["create"].as_bool() == Some(true)),
        "surge.probe" => Ok(json!(identity::probe(root)?)),
        "surge.inspect" => {
            let source = args["source"].as_str().context("Missing Surge source")?;
            let values = match args.get("values") {
                Some(v) => serde_json::from_value(v.clone())?,
                None => BTreeMap::new(),
            };
            let mut c = Candidate::default();
            c.add(parse(source, &values)?, None)?;
            c.prefix()?;
            Ok(serde_json::to_value(c.review)?)
        }
        "surge.review" => {
            let c = candidate(
                &serde_json::to_vec(&args["catalog"])?,
                args["profileID"].as_str().unwrap_or_default(),
            )?;
            let prefix = c.prefix()?;
            if let Some(yaml) = args["yaml"].as_str() {
                let (raw, _) =
                    crate::profile::parse(yaml, &Default::default(), cfg!(target_os = "ios"))?;
                let mut targets = HashSet::from([
                    "DIRECT",
                    "REJECT",
                    "REJECT-DROP",
                    "PASS",
                    "PASS-RULE",
                    "GLOBAL",
                    "COMPATIBLE",
                ]);
                targets.extend(
                    raw.proxies
                        .iter()
                        .flatten()
                        .filter_map(|p| p.get("name")?.as_str()),
                );
                targets.extend(raw.proxy_groups.iter().flatten().map(|g| g.name.as_str()));
                for r in prefix {
                    ensure!(
                        targets.contains(r.adapter()),
                        "Unknown Surge policy: {}",
                        r.adapter()
                    );
                }
            }
            if c.review.needs_https && root.join("Private/identity.json").exists() {
                c.policy.build(identity::authority(root)?)?;
            }
            Ok(serde_json::to_value(c.review)?)
        }
        _ => bail!("Unknown module operation"),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    const ID: &str = "BB4BA329-3C2C-4F94-9FEE-E8BCDB7C1C3E";
    #[test]
    fn only_native_sections_are_admitted() {
        for input in [
            "mitm: {enable: true}",
            "[URL Rewrite]\n^https://example.test - reject",
            "[Script]\ntask = type=cron, script-path=task.js",
            "[Host]\na = b",
            "[MITM]\nca-p12 = external",
            "[Header Rewrite]\n[ header-del X-Test",
            "[Header Rewrite]\n. header-add Host test",
        ] {
            assert!(
                dispatch("surge.inspect", &json!({"source":input}), Path::new("/")).is_err(),
                "{input}"
            );
        }
    }
    #[test]
    fn policy_and_scope_require_approval() {
        let root = tempfile::tempdir().unwrap();
        std::fs::create_dir(root.path().join("Private")).unwrap();
        let cert = identity::identity(root.path(), true).unwrap();
        let mut m = json!({"id":ID,"source":"[MITM]\nhostname = %APPEND% -skip.example.test, *.example.test\n[Header Rewrite]\nhttp-request ^https://api header-add X-Demo yes\n[Rule]\nDOMAIN,example.test,REJECT", "enabled":true,"profileID":ID});
        let raw = meow_config::parse_raw_yaml("rules: ['MATCH,DIRECT']").unwrap();
        let cfg = meow_config::rebuild_from_raw(&raw).unwrap();
        let eval = |m: &Value, id: &str| {
            let mut rules = vec![];
            let https = apply(
                root.path(),
                &serde_json::to_vec(&[m]).unwrap(),
                id,
                &cfg.proxies,
                &mut rules,
            )?;
            anyhow::Ok((rules, https))
        };
        assert!(eval(&m, ID).is_err());
        assert!(eval(&m, "").unwrap().0.is_empty());
        m["allowPolicy"] = json!(true);
        m["allowHTTPS"] = json!(true);
        assert!(eval(&m, ID).is_err());
        m["caFingerprint"] = cert["sha256"].clone();
        let (rules, policy) = eval(&m, ID).unwrap();
        assert_eq!(rules[0].adapter(), "REJECT");
        let policy = policy.unwrap();
        assert!(policy.matches("api.example.test", 443));
        assert!(!policy.matches("skip.example.test", 443));
        assert!(!policy.matches("api.example.test", 80));
        m["enabled"] = json!(false);
        assert!(eval(&m, ID).unwrap().1.is_none());
    }
}
