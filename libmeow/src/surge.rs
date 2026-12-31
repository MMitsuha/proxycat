//! A catalog only orders original Surge sources and records device-local
//! grants. No translated rule or generated signing identity is serialized.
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
    fn inspection_keeps_defaults_across_all_argument_declarations() {
        let source = "\u{feff}#!arguments=site:old.test, extra:abc:def\n\
                      #!name=Example\n#! ArGuMeNtS = target : REJECT, optional\n\
                      [Rule]\nDOMAIN,{{{site}}},{{{target}}}\n#!arguments=ignored:1";
        let review = dispatch(
            "surge.inspect",
            &json!({"source":source,"values":{"site":"new.test"}}),
            Path::new("/"),
        )
        .unwrap();
        assert_eq!(
            review["arguments"],
            json!({"site":"old.test","target":"REJECT","extra":"abc:def","optional":""})
        );
        assert_eq!(review["rules"], json!(["DOMAIN,new.test,REJECT"]));
    }

    #[test]
    fn only_native_sections_are_admitted() {
        for input in [
            "mitm: {enable: true}",
            "[URL Rewrite]\n^https://example.test - reject",
            "[Script]\ntask = type=cron, script-path=task.js",
            "[Host]\na = b",
            "[MITM]\nhostname = %INSERT%",
            "[Script]\n[Rule]\nDOMAIN,example.test,DIRECT",
            "[MITM]\nhostname = api.example.test\nskip-server-cert-verify = true",
            "#!system=linux\n[Rule]\nDOMAIN,example.test,DIRECT",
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
    fn review_displays_only_the_effective_host_order() {
        let text = "[MITM]\nhostname = old.test\nhostname = *.test\nhostname = %INSERT% -skip.test,other.test\nhostname = %APPEND% example.test:8443";
        let result = dispatch("surge.inspect", &json!({"source":text}), Path::new("/")).unwrap();
        assert_eq!(
            result["hosts"],
            json!(["-skip.test", "other.test", "*.test", "example.test:8443"])
        );
    }
    #[test]
    fn policy_and_scope_require_approval() {
        let root = tempfile::tempdir().unwrap();
        std::fs::create_dir(root.path().join("Private")).unwrap();
        let cert = identity::identity(root.path(), true).unwrap();
        let mut m = json!({"id":ID,"source":"[MITM]\nhostname = %APPEND% -skip.example.test, *.example.test\n[Header Rewrite]\nhttp-request ^https://api header-add X-Demo yes\n[Rule]\nDOMAIN,example.test,REJECT", "enabled":true,"profileID":ID});
        let raw = meow_config::parse_raw_yaml("rules: ['MATCH,DIRECT']").unwrap();
        let cfg = meow_config::rebuild_from_raw(&raw).unwrap();
        let eval = |m: &Value, id: &str, grant: Option<&str>| {
            let mut rules = vec![];
            let (https, _) = apply(
                root.path(),
                &serde_json::to_vec(&[m]).unwrap(),
                id,
                grant,
                &cfg.proxies,
                &mut rules,
            )?;
            anyhow::Ok((rules, https))
        };
        let grant = |m: &Value, fingerprint: &Value| {
            dispatch(
                "surge.grant",
                &json!({"catalog":[m],"profileID":ID,"caFingerprint":fingerprint}),
                root.path(),
            )
        };
        assert!(eval(&m, ID, None).is_err());
        assert!(eval(&m, "", None).unwrap().0.is_empty());
        m["allowPolicy"] = json!(true);
        m["allowHTTPS"] = json!(true);
        assert!(eval(&m, ID, None).is_err());
        m["caFingerprint"] = cert["sha256"].clone();
        let wrong = json!("f".repeat(64));
        assert!(grant(&m, &wrong).is_err());
        let verified = grant(&m, &cert["sha256"]).unwrap();
        assert!(eval(&m, ID, None).is_err());
        let (rules, policy) = eval(&m, ID, verified.as_str()).unwrap();
        assert_eq!(rules[0].adapter(), "REJECT");
        let policy = policy.unwrap();
        assert!(policy.matches("api.example.test", 443));
        assert!(!policy.matches("skip.example.test", 443));
        assert!(!policy.matches("api.example.test", 80));
        // An internally consistent receipt still cannot authorize another
        // identity on disk.
        m["caFingerprint"] = wrong.clone();
        let other = grant(&m, &wrong).unwrap();
        assert!(eval(&m, ID, other.as_str()).is_err());
        m["enabled"] = json!(false);
        assert!(eval(&m, ID, None).unwrap().1.is_none());
    }

    #[test]
    fn grant_digest_canonicalizes_uuid_case() {
        let root = tempfile::tempdir().unwrap();
        std::fs::create_dir(root.path().join("Private")).unwrap();
        let cert = identity::identity(root.path(), true).unwrap();
        let upper = ID;
        let lower = ID.to_ascii_lowercase();
        let make = |id: &str, profile: &str| {
            json!({
                "id": id,
                "profileID": profile,
                "enabled": true,
                "allowPolicy": true,
                "allowHTTPS": true,
                "caFingerprint": cert["sha256"],
                "source": "[MITM]\nhostname = api.example.test\n[Rule]\nDOMAIN,example.test,DIRECT"
            })
        };
        let upper_record = make(upper, upper);
        let lower_record = make(&lower, &lower);
        let upper_bytes = serde_json::to_vec(&[&upper_record]).unwrap();
        let lower_bytes = serde_json::to_vec(&[&lower_record]).unwrap();
        assert_eq!(
            grant_digest(&upper_bytes, upper).unwrap(),
            grant_digest(&lower_bytes, &lower).unwrap()
        );
        assert_eq!(
            grant_digest(&upper_bytes, &lower).unwrap(),
            grant_digest(&lower_bytes, upper).unwrap()
        );
        let grant_lower = dispatch(
            "surge.grant",
            &json!({"catalog": [&lower_record], "profileID": lower, "caFingerprint": cert["sha256"]}),
            root.path(),
        )
        .unwrap();
        let raw = meow_config::parse_raw_yaml("rules: ['MATCH,DIRECT']").unwrap();
        let cfg = meow_config::rebuild_from_raw(&raw).unwrap();
        let mut rules = vec![];
        let (policy, _) = apply(
            root.path(),
            &upper_bytes,
            upper,
            grant_lower.as_str(),
            &cfg.proxies,
            &mut rules,
        )
        .unwrap();
        assert!(policy.is_some());
    }
}
