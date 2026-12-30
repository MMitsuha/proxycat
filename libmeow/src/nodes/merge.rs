use super::{document, items, list, name};
use anyhow::{ensure, Context, Result};
use serde_json::{json, Value};
use std::collections::{HashMap, HashSet};

pub(super) fn merge(sources: &[Value]) -> Result<String> {
    ensure!(sources.len() >= 2, "Select at least two profiles");
    let source = sources[0].as_str().context("Missing first profile")?;
    let base = document::profile(source)?;
    let mut result = base.clone();
    let mut nodes = HashSet::new();
    let mut groups = HashMap::new();
    for node in items(&base, "proxies") {
        nodes.insert(name(node)?.to_owned());
    }
    for (i, group) in items(&base, "proxy-groups").iter().enumerate() {
        groups.insert(name(group)?.to_owned(), i);
    }
    let mut rules = Vec::new();
    let mut fallbacks = Vec::new();
    let mut seen = HashSet::new();
    for (index, source) in sources.iter().enumerate() {
        let yaml = source.as_str().context("Invalid merge source")?;
        let extra;
        let doc = if index == 0 {
            &base
        } else {
            extra = document::profile(yaml).with_context(|| format!("Profile {}", index + 1))?;
            document::check_movable(yaml)?;
            for node in items(&extra, "proxies") {
                let key = name(node)?;
                ensure!(
                    !groups.contains_key(key),
                    "A node and a group have the same name"
                );
                if nodes.insert(key.to_owned()) {
                    list(&mut result, "proxies")?.push(node.clone());
                }
            }
            for group in items(&extra, "proxy-groups") {
                let key = name(group)?;
                ensure!(
                    !nodes.contains(key),
                    "A group and a node have the same name"
                );
                let entries = list(&mut result, "proxy-groups")?;
                if let Some(&i) = groups.get(key) {
                    for field in ["proxies", "use"] {
                        let incoming = items(group, field);
                        if incoming.is_empty() {
                            continue;
                        }
                        let members = list(&mut entries[i], field)?;
                        let mut seen: HashSet<_> = members.iter().cloned().collect();
                        for member in incoming {
                            ensure!(member.is_string(), "Invalid group member");
                            if seen.insert(member.clone()) {
                                members.push(member.clone());
                            }
                        }
                    }
                } else {
                    groups.insert(key.to_owned(), entries.len());
                    entries.push(group.clone());
                }
            }
            for section in ["proxy-providers", "rule-providers", "sub-rules"] {
                if let Some(mapping) = extra[section].as_object().filter(|v| !v.is_empty()) {
                    if result[section].is_null() {
                        result[section] = json!({});
                    }
                    let dest = result[section]
                        .as_object_mut()
                        .context("Invalid provider or sub-rule mapping")?;
                    for (key, value) in mapping {
                        dest.entry(key).or_insert_with(|| value.clone());
                    }
                }
            }
            &extra
        };
        for rule in items(doc, "rules") {
            let line = rule.as_str().context("Expected a text rule")?;
            if !seen.insert(line.to_owned()) {
                continue;
            }
            let kind = line.split(',').next().unwrap_or_default().trim();
            if kind.eq_ignore_ascii_case("MATCH") {
                fallbacks.push(rule.clone());
            } else {
                rules.push(rule.clone());
            }
        }
    }
    if !rules.is_empty() || !fallbacks.is_empty() {
        rules.extend(fallbacks);
        result["rules"] = Value::Array(rules);
    }
    document::write(source, &base, &result, true)
}
