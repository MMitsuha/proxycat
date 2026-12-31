use crate::profile::BUILTIN_POLICIES;
use anyhow::{ensure, Context, Result};
use meow_common::RuleType;
use meow_rules::sub_rule_cond::{parse_cond, parse_sub_rule_reference};
use serde::{
    de::{IgnoredAny, MapAccess, Visitor},
    Deserialize, Deserializer,
};
use serde_json::{json, Value};
use serde_saphyr::Spanned;
use std::{collections::BTreeMap, ops::Range, sync::Arc};

#[derive(Default)]
pub(super) struct Document {
    pub(super) keys: Vec<Spanned<String>>,
    pub(super) providers: BTreeMap<String, IgnoredAny>,
    pub(super) rules: Vec<Spanned<String>>,
    pub(super) sub_rules: BTreeMap<String, Vec<Spanned<String>>>,
    pub(super) proxies: Vec<Spanned<Named>>,
    pub(super) proxy_groups: Vec<Spanned<Named>>,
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
pub(super) struct Named {
    pub(super) name: String,
    pub(super) proxies: Vec<String>,
    #[serde(rename = "use")]
    pub(super) providers: Vec<String>,
}

pub(super) fn document(yaml: &str) -> Result<Document> {
    crate::profile::read_yaml(yaml)
}

impl Document {
    pub(super) fn list(&self, scope: &str) -> &[Spanned<String>] {
        if scope.is_empty() {
            &self.rules
        } else {
            self.sub_rules.get(scope).map_or(&[], Vec::as_slice)
        }
    }

    pub(super) fn names(&self) -> Vec<&str> {
        BUILTIN_POLICIES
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

pub(super) fn empty_geo_context() -> meow_rules::ParserContext {
    meow_rules::ParserContext {
        geoip: Some(Arc::default()),
        asn: Some(Arc::default()),
        geosite: None,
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
            context: empty_geo_context(),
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

pub(super) fn location(yaml: &str, args: &Value) -> Result<Value> {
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
