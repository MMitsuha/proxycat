use super::{is_comment_or_blank, read_yaml};
use anyhow::{bail, ensure, Context, Result};
use meow_common::{Rule, RuleType};
use meow_config::{
    raw::{RawConfig, RawRuleProvider},
    rule_provider::{PrefetchedPayloads, ProviderType, RuleProvider},
};
use meow_rules::{RuleSetBehavior, RuleSetFormat};
use serde_json::Value;
use std::{
    collections::{HashMap, HashSet},
    path::Path,
    sync::Arc,
};

// RuleProvider::snapshot returns a RuleSet with no predicate iterator.
// Retain readiness by provider name, so an unrelated or earlier hit can
// still be conclusive. The live RuleSet stays in charge of all matching.
#[derive(Default)]
pub(crate) struct ProviderChecks {
    issues: HashMap<String, &'static str>,
}

type Providers = HashMap<String, Arc<RuleProvider>>;
type Adapters = HashMap<smol_str::SmolStr, Arc<dyn meow_common::Proxy>>;
type Blocks = meow_config::sub_rules_parser::SubRuleBlocks;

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
                    .filter(|v| !is_comment_or_blank(v))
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

    // Missing databases can yield empty indexes offline. An installed but
    // empty provider can represent a failed download or unreadable cache.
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
        if rule.rule_type() == RuleType::SubRule {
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
