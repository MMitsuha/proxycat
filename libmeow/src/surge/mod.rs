//! A catalog only orders original Surge sources and records device-local
//! grants. No translated rule or generated signing identity is serialized.
#[cfg(test)]
mod tests;

use crate::identity;
use anyhow::{bail, ensure, Context, Result};
use meow_common::{conn::HttpsPolicy, Rule};
use meow_http::PolicyBuilder;
use meow_module::{HttpsSection, Module};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use sha2::{Digest, Sha256};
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
struct Review {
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

pub(crate) struct ParsedRuleLine {
    pub module_id: String,
    pub line: usize,
    pub text: String,
    pub rule: Box<dyn Rule>,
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
    // The native parser only reports directives under Script. An empty
    // or platform-filtered script section must not be advertised as supported.
    ensure!(
        !source.trim_start_matches('\u{feff}').lines().any(|line| {
            line.trim()
                .strip_prefix('[')
                .and_then(|s| s.strip_suffix(']'))
                .is_some_and(|s| s.trim().eq_ignore_ascii_case("script"))
        }),
        "Script sections are unavailable in this build"
    );
    ensure!(
        !m.rules.is_empty() || !m.https.is_empty(),
        "No active Surge rules"
    );
    Ok(m)
}

impl Review {
    // The native parser validates and expands every declaration, but its
    // metadata map retains only the last value per key. For the editor, read
    // the defaults from the already validated preamble, never the body.
    fn describe_arguments(&mut self, source: &str) {
        for line in source.trim_start_matches('\u{feff}').lines().map(str::trim) {
            if line.starts_with('[') {
                break;
            }
            let Some((key, value)) = line.strip_prefix("#!").and_then(|s| s.split_once('=')) else {
                continue;
            };
            if key.trim().eq_ignore_ascii_case("arguments") {
                for item in value.split(',') {
                    let (name, default) = item.split_once(':').unwrap_or((item, ""));
                    self.arguments
                        .insert(name.trim().into(), default.trim().into());
                }
            }
        }
    }

    // For display only. PolicyBuilder has already validated the directives
    // and remains solely responsible for matching and HTTPS processing.
    fn describe_hosts(&mut self, assignment: &str) {
        let value = assignment
            .split_once('=')
            .map_or("", |(_, value)| value.trim());
        let (items, insert) = if let Some(list) = value.strip_prefix("%INSERT%") {
            (list, true)
        } else if let Some(list) = value.strip_prefix("%APPEND%") {
            (list, false)
        } else {
            self.hosts.clear();
            (value, false)
        };
        let start = self.hosts.len();
        self.hosts.extend(
            items
                .split(',')
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(str::to_owned),
        );
        if insert {
            self.hosts.rotate_left(start);
        }
    }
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
        }
        for line in module.https {
            self.expanded += line.value.len();
            review.needs_https = true;
            match line.section {
                HttpsSection::Mitm => review.describe_hosts(&line.value),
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

/// Only execution inputs of the applied profile belong to its approval.
/// Renaming a module and refreshing a timestamp cannot revoke a live session.
pub fn grant_digest(bytes: &[u8], profile: &str) -> Result<[u8; 32]> {
    let records: Vec<Record> = serde_json::from_slice(bytes)?;
    let mut digest = Sha256::new();
    for r in records.iter().filter(|r| {
        r.enabled
            && r.profile
                .as_ref()
                .is_none_or(|id| id.eq_ignore_ascii_case(profile))
    }) {
        let id = uuid::Uuid::parse_str(&r.id)?;
        let scope = r
            .profile
            .as_deref()
            .map(uuid::Uuid::parse_str)
            .transpose()?;
        serde_json::to_writer(
            &mut digest,
            &(
                id.as_bytes(),
                scope.as_ref().map(uuid::Uuid::as_bytes),
                &r.source,
                &r.values,
                r.allow_policy,
                r.allow_https,
                &r.ca_fingerprint,
            ),
        )?;
    }
    Ok(digest.finalize().into())
}

// Swift evaluates system trust on a particular in-memory snapshot. The
// selected UUID matters even when all modules are global. This is a snapshot
// identifier for private IPC, never a persisted grant or a trust anchor.
fn https_grant(profile: &str, modules: &[u8; 32], fingerprint: &str) -> Result<String> {
    ensure!(
        fingerprint.len() == 64 && fingerprint.bytes().all(|b| b.is_ascii_hexdigit()),
        "Invalid local certificate approval"
    );
    let mut digest = Sha256::new();
    digest.update(uuid::Uuid::parse_str(profile)?.as_bytes());
    digest.update(modules);
    digest.update(fingerprint.as_bytes());
    Ok(format!("{:x}", digest.finalize()))
}

// Reuse the same module order, argument expansion, and rule parser in offline rule tests.
pub(crate) fn parsed_rule_lines(bytes: &[u8], profile: &str) -> Result<Vec<ParsedRuleLine>> {
    if bytes.is_empty() {
        return Ok(vec![]);
    }
    let c = candidate(bytes, profile)?;
    let rules = c.prefix()?;
    Ok(c.origins
        .into_iter()
        .zip(c.review.rules)
        .zip(rules)
        .map(|(((module_id, line), text), rule)| ParsedRuleLine {
            module_id,
            line,
            text,
            rule,
        })
        .collect())
}

pub fn apply(
    root: &Path,
    bytes: &[u8],
    profile: &str,
    verified_grant: Option<&str>,
    proxies: &std::collections::HashMap<smol_str::SmolStr, Arc<dyn meow_common::Proxy>>,
    rules: &mut Vec<Box<dyn Rule>>,
) -> Result<(HttpsPolicy, [u8; 32])> {
    let c = candidate(bytes, profile)?;
    let digest = grant_digest(bytes, profile)?;
    let mut prefix = c.prefix()?;
    for r in &prefix {
        ensure!(
            proxies.contains_key(r.adapter()),
            "Missing Surge rule policy: {}",
            r.adapter()
        );
    }
    let https = if let Some(expected) = c.fingerprint {
        let required = https_grant(profile, &digest, &expected)?;
        ensure!(
            verified_grant == Some(required.as_str()),
            "HTTPS approval changed. Verify the local certificate again."
        );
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
    Ok((https, digest))
}

pub fn dispatch(op: &str, args: &Value, root: &Path) -> Result<Value> {
    match op {
        "surge.identity" => identity::identity(root, args["create"].as_bool() == Some(true)),
        "surge.probe" => Ok(json!(identity::probe(root)?)),
        "surge.grant" => {
            let profile = args["profileID"].as_str().context("Missing profile")?;
            let fingerprint = args["caFingerprint"]
                .as_str()
                .context("Missing local certificate approval")?;
            let bytes = serde_json::to_vec(&args["catalog"])?;
            ensure!(
                candidate(&bytes, profile)?.fingerprint.as_deref() == Some(fingerprint),
                "Review the local certificate before enabling HTTPS"
            );
            Ok(json!(https_grant(
                profile,
                &grant_digest(&bytes, profile)?,
                fingerprint
            )?))
        }
        "surge.inspect" => {
            let source = args["source"].as_str().context("Missing Surge source")?;
            let values = match args.get("values") {
                Some(v) => serde_json::from_value(v.clone())?,
                None => BTreeMap::new(),
            };
            let mut c = Candidate::default();
            c.add(parse(source, &values)?, None)?;
            c.prefix()?;
            c.review.describe_arguments(source);
            ensure!(
                !c.review.rules.is_empty()
                    || !c.review.headers.is_empty()
                    || !c.review.hosts.is_empty(),
                "No active Surge rules"
            );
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
                let mut targets = HashSet::from(crate::profile::BUILTIN_POLICIES);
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
