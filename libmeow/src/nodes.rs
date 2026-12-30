//! Offline form operations. ProfileStore validates and compares the on-disk
//! snapshot at save, after these pure transforms have produced a candidate.
mod document;
mod links;
mod merge;
mod schema;
#[cfg(test)]
mod tests;

use anyhow::{bail, ensure, Context, Result};
use serde_json::{json, Value};
use std::collections::HashSet;

pub fn dispatch(op: &str, args: &Value) -> Result<Value> {
    let yaml = || args["yaml"].as_str().context("Missing profile");
    match op {
        "nodes.schema" => Ok(serde_json::to_value(&*schema::SCHEMA)?),
        "nodes.catalog" => {
            let profile = document::profile(yaml()?)?;
            let nodes = items(&profile, "proxies")
                .iter()
                .map(schema::project)
                .collect::<Result<Vec<_>>>()?;
            let groups = items(&profile, "proxy-groups")
                .iter()
                .map(name)
                .collect::<Result<Vec<_>>>()?;
            Ok(json!({"nodes":nodes,"groups":groups}))
        }
        "nodes.parse" => {
            let node = links::parse(args["link"].as_str().context("Missing link")?)?;
            Ok(json!({"fields":schema::project(&node)?,"template":node.to_string()}))
        }
        "nodes.apply" => Ok(apply(yaml()?, args)?.into()),
        "nodes.merge" => {
            Ok(merge::merge(args["sources"].as_array().context("Missing profiles")?)?.into())
        }
        _ => bail!("Unknown node operation"),
    }
}

fn items<'a>(value: &'a Value, key: &str) -> &'a [Value] {
    value[key].as_array().map_or(&[], Vec::as_slice)
}

fn list<'a>(value: &'a mut Value, key: &str) -> Result<&'a mut Vec<Value>> {
    let array = value
        .as_object_mut()
        .context("Expected a YAML mapping")?
        .entry(key)
        .or_insert(Value::Null);
    if array.is_null() {
        *array = json!([]);
    }
    array
        .as_array_mut()
        .with_context(|| format!("Expected a list for {key}"))
}

fn name(value: &Value) -> Result<&str> {
    value["name"]
        .as_str()
        .filter(|s| !s.trim().is_empty())
        .context("Expected a non-empty node or group name")
}

fn check_names(profile: &Value) -> Result<()> {
    let mut names = HashSet::new();
    for key in ["proxies", "proxy-groups"] {
        for entry in items(profile, key) {
            ensure!(names.insert(name(entry)?), "Duplicate node or group name");
            if key == "proxies" {
                schema::options(entry["type"].as_str().context("Missing node type")?)?;
                if let Some(password) = entry.get("password") {
                    ensure!(
                        password.is_string() || password.is_null(),
                        "Quote the proxy password as a string"
                    );
                }
            }
        }
    }
    Ok(())
}

fn apply(yaml: &str, args: &Value) -> Result<String> {
    let before = document::profile(yaml)?;
    let original = args["originalName"].as_str().unwrap_or_default();
    let template = args["template"].as_str().unwrap_or_default();
    let group = args["group"].as_str().unwrap_or_default();
    let fields = args["fields"].as_object().context("Missing node changes")?;
    let mut after = before.clone();
    let nodes = list(&mut after, "proxies")?;
    let node = if original.is_empty() {
        let draft = if template.is_empty() {
            json!({})
        } else {
            document::mapping(template)?
        };
        nodes.push(draft);
        nodes.last_mut().context("Missing new node")?
    } else {
        ensure!(
            template.is_empty(),
            "Cannot replace an existing node with a template"
        );
        nodes
            .iter_mut()
            .find(|v| v["name"] == original)
            .context("Node no longer exists")?
    };
    let protocol = node["type"]
        .as_str()
        .or_else(|| fields.get("type")?.as_str())
        .context("Missing proxy type")?;
    let opts = schema::options(protocol)?;
    if let Some(kind) = fields.get("type") {
        ensure!(kind == protocol, "Cannot change a node's protocol");
    }
    let map = node.as_object_mut().context("Invalid node template")?;
    for (key, v) in fields {
        ensure!(!key.trim().is_empty(), "Missing option key");
        if v.is_null() {
            map.remove(key);
        } else {
            map.insert(
                key.clone(),
                schema::decode(opts, key, v.as_str().context("Expected option text")?)?,
            );
        }
    }
    let new_name = name(node)?.to_owned();
    if new_name != original {
        ensure!(
            new_name.trim() == new_name && !new_name.contains([',', '\n', '\r', '\0']),
            "Invalid proxy name"
        );
        ensure!(
            !matches!(
                new_name.as_str(),
                "DIRECT"
                    | "REJECT"
                    | "REJECT-DROP"
                    | "PASS"
                    | "PASS-RULE"
                    | "COMPATIBLE"
                    | "GLOBAL"
            ),
            "Reserved proxy name"
        );
        check_names(&after)?;
        if !original.is_empty() {
            rename(&mut after, original, &new_name)?;
        }
    }
    if !group.is_empty() {
        let target = list(&mut after, "proxy-groups")?
            .iter_mut()
            .find(|v| v["name"] == group)
            .context("Group no longer exists")?;
        let members = list(target, "proxies")?;
        if !members.iter().any(|v| v == &new_name) {
            members.push(new_name.into());
        }
    }
    document::write(yaml, &before, &after, false)
}

fn replace_reference(item: &mut Value, key: &str, old: &str, new: &str) {
    if let Some(value) = item.get_mut(key).filter(|v| v.as_str() == Some(old)) {
        *value = new.into();
    }
}

fn rename(profile: &mut Value, old: &str, new: &str) -> Result<()> {
    ensure!(
        !old.contains(',') && old.trim() == old,
        "Ambiguous source name"
    );
    for group in profile
        .get_mut("proxy-groups")
        .and_then(Value::as_array_mut)
        .into_iter()
        .flatten()
    {
        if group["include-all"] == true || group["include-all-proxies"] == true {
            ensure!(
                group["filter"].is_null() && group["exclude-filter"].is_null(),
                "Check name filters before renaming this node"
            );
        }
        for member in group
            .get_mut("proxies")
            .and_then(Value::as_array_mut)
            .into_iter()
            .flatten()
        {
            ensure!(member.is_string(), "Ambiguous group member");
            if member == old {
                *member = new.into();
            }
        }
    }
    for (section, key) in [("proxies", "dialer-proxy"), ("listeners", "proxy")] {
        for entry in profile
            .get_mut(section)
            .and_then(Value::as_array_mut)
            .into_iter()
            .flatten()
        {
            replace_reference(entry, key, old, new);
        }
    }
    for (section, key) in [("ntp", "dialer-proxy"), ("geodata", "proxy")] {
        if let Some(section) = profile.get_mut(section) {
            replace_reference(section, key, old, new);
        }
    }
    for section in ["proxy-providers", "rule-providers"] {
        if let Some(providers) = profile.get_mut(section).and_then(Value::as_object_mut) {
            for provider in providers.values_mut() {
                replace_reference(provider, "proxy", old, new);
                if section == "proxy-providers" {
                    replace_reference(provider, "dialer-proxy", old, new);
                    if let Some(opts) = provider.get_mut("override") {
                        replace_reference(opts, "dialer-proxy", old, new);
                    }
                    for item in provider
                        .get_mut("payload")
                        .and_then(Value::as_array_mut)
                        .into_iter()
                        .flatten()
                    {
                        replace_reference(item, "dialer-proxy", old, new);
                    }
                }
            }
        }
    }
    if let Some(dns) = profile.get_mut("dns") {
        for key in [
            "nameserver",
            "fallback",
            "default-nameserver",
            "proxy-server-nameserver",
            "direct-nameserver",
            "nameserver-policy",
            "proxy-server-nameserver-policy",
        ] {
            if let Some(value) = dns.get_mut(key) {
                rename_nameservers(value, old, new)?;
            }
        }
    }
    if let Some(rules) = profile.get_mut("rules") {
        rename_rules(rules, old, new)?;
    }
    if let Some(blocks) = profile.get_mut("sub-rules").and_then(Value::as_object_mut) {
        for rules in blocks.values_mut() {
            rename_rules(rules, old, new)?;
        }
    }
    Ok(())
}

// On encrypted nameservers # is SNI, on plain ones it selects a proxy.
// Ask the kernel which it is and verify that rewriting leaves the URL intact.
fn rename_nameservers(value: &mut Value, old: &str, new: &str) -> Result<()> {
    use meow_dns::NameServerEntry;
    match value {
        Value::Array(values) => {
            for v in values {
                rename_nameservers(v, old, new)?;
            }
        }
        Value::Object(entries) => {
            for v in entries.values_mut() {
                rename_nameservers(v, old, new)?;
            }
        }
        Value::String(s) if s.contains(['#', '?']) => {
            let entry = NameServerEntry::parse(s)
                .ok()
                .context("Ambiguous DNS reference")?;
            if entry.proxy.as_deref() != Some(old) {
                return Ok(());
            }
            if let Some(offset) = s.rfind("proxy=") {
                let start = offset + "proxy=".len();
                let end = s[start..].find(['&', '#']).map_or(s.len(), |n| start + n);
                s.replace_range(start..end, &urlencoding::encode(new));
            } else {
                let start = s.find('#').context("Cannot locate DNS proxy")? + 1;
                s.replace_range(start.., new);
            }
            let next = NameServerEntry::parse(s)
                .ok()
                .context("Invalid DNS proxy name")?;
            ensure!(
                next.proxy.as_deref() == Some(new) && next.url == entry.url,
                "Ambiguous DNS rewrite"
            );
        }
        _ => {}
    }
    Ok(())
}

fn rename_rules(rules: &mut Value, old: &str, new: &str) -> Result<()> {
    for rule in rules.as_array_mut().into_iter().flatten() {
        let line = rule.as_str().context("Expected a text rule")?;
        let (kind, tail) = line.split_once(',').context("Ambiguous routing rule")?;
        let kind = meow_common::RuleType::from_mihomo_name(kind.trim())
            .map(|k| k.as_str())
            .unwrap_or(kind.trim());
        // Match meow-rules' grammar. SUB-RULE names a block. Only regex
        // and logic payloads reserve all intervening comma fields.
        let start = match kind {
            _ if kind.eq_ignore_ascii_case("SUB-RULE") => continue,
            "MATCH" => line.len() - tail.len(),
            "AND" | "OR" | "NOT" | "DOMAIN-REGEX" | "PROCESS-NAME-REGEX" | "PROCESS-PATH-REGEX" => {
                line.rfind(',').context("Missing policy")? + 1
            }
            "DOMAIN"
            | "DOMAIN-SUFFIX"
            | "DOMAIN-KEYWORD"
            | "DOMAIN-WILDCARD"
            | "GEOIP"
            | "SRC-GEOIP"
            | "GEOSITE"
            | "IP-CIDR"
            | "IP-CIDR6"
            | "SRC-IP-CIDR"
            | "IP-ASN"
            | "SRC-IP-ASN"
            | "IP-SUFFIX"
            | "SRC-IP-SUFFIX"
            | "SRC-PORT"
            | "DST-PORT"
            | "IN-PORT"
            | "IN-NAME"
            | "IN-TYPE"
            | "IN-USER"
            | "DSCP"
            | "PROCESS-NAME"
            | "PROCESS-PATH"
            | "PROCESS-NAME-WILDCARD"
            | "PROCESS-PATH-WILDCARD"
            | "NETWORK"
            | "UID"
            | "RULE-SET"
            | "REMATCH-NAME" => {
                line.len() - tail.len() + tail.find(',').context("Missing policy")? + 1
            }
            _ => bail!("Cannot safely rename a policy in an unrecognized rule"),
        };
        let field = line[start..].split(',').next().context("Missing policy")?;
        ensure!(!field.trim().is_empty(), "Missing policy");
        if field.trim() == old {
            let start = start + field.len() - field.trim_start().len();
            let mut updated = line.to_owned();
            updated.replace_range(start..start + old.len(), new);
            *rule = updated.into();
        }
    }
    Ok(())
}
