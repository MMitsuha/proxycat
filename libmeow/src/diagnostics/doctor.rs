use super::syntax::{document, RuleSyntax};
use crate::profile::{
    is_comment_or_blank, ParseError, BUILTIN_POLICIES, CONTROLLER_KEYS, LOG_LEVELS,
};
use anyhow::Result;
use serde_json::{json, Value};
use std::collections::{HashMap, HashSet};

fn finding(code: &str, line: u64, subject: &str) -> Value {
    json!({"code":code,"line":line,"subject":subject})
}

pub(super) fn doctor(yaml: &str, args: &Value) -> Result<Value> {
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
        } else if defined.insert(name, line).is_some() || BUILTIN_POLICIES.contains(&name.as_str())
        {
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
            if is_comment_or_blank(&row.value) {
                continue;
            }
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
    let level = LOG_LEVELS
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
            key if CONTROLLER_KEYS.contains(&key) => out.push(finding("controller", n, key)),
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
        match err.downcast_ref::<ParseError>() {
            Some(ParseError::ScopedRoutesUnsupported) => {
                if !out.iter().any(|v| v["code"] == "scopedRoutes") {
                    out.push(finding(
                        "scopedRoutes",
                        line_of("proxycat-ios-route-mode"),
                        "proxycat-ios-route-mode",
                    ));
                }
            }
            Some(ParseError::InvalidRoutes(subject, _)) => {
                out.push(finding("invalidRoutes", line_of(subject), subject));
            }
            Some(ParseError::ReservedKey(key)) => {
                out.push(finding("invalidDefinition", line_of(key), key));
            }
            Some(ParseError::ProviderPath(section, _)) => {
                out.push(finding("invalidDefinition", line_of(section), section));
            }
            Some(ParseError::Subscriptions) => {
                out.push(finding(
                    "invalidDefinition",
                    line_of("subscriptions"),
                    "subscriptions",
                ));
            }
            Some(ParseError::Yaml(_)) | None => {
                out.push(finding("invalidYAML", 0, ""));
            }
        }
    }
    out.sort_by_key(|v| v["line"].as_u64());
    Ok(json!(out))
}
