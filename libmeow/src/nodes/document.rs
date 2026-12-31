//! Retain the original document and apply disjoint byte edits. The typed
//! tree is authoritative for values, the event stream only supplies spans.
use anyhow::{bail, ensure, Context, Result};
use serde_json::Value;
use serde_saphyr::granit_parser::{Event, Parser, Span, StructureStyle};
use std::{collections::HashMap, ops::Range};

pub(super) fn mapping(yaml: &str) -> Result<Value> {
    let value: Value = meow_common::yaml::run_on_parse_stack(yaml, |source| {
        let opts = serde_saphyr::options! {
            strict_booleans:true, reject_unsupported_tags:true, with_snippet:false,
            merge_keys:serde_saphyr::MergeKeyPolicy::Error,
            budget:serde_saphyr::budget!{max_depth:meow_common::yaml::MAX_DEPTH},
        };
        serde_saphyr::from_str_with_options(source, opts)
    })??;
    ensure!(value.is_object(), "Expected a YAML mapping");
    Ok(value)
}

pub(super) fn profile(yaml: &str) -> Result<Value> {
    crate::profile::parse(yaml, &Default::default(), cfg!(target_os = "ios"))?;
    let value = mapping(yaml)?;
    super::check_names(&value)?;
    Ok(value)
}

#[derive(Default)]
struct Node {
    // For mappings, entry includes the key while start points to the value.
    entry: usize,
    key: Option<String>,
    start: usize,
    end: usize,
    flow: bool,
    shared: bool,
    children: Vec<Node>,
}
impl Node {
    fn contains_shared(&self) -> bool {
        self.shared || self.children.iter().any(Self::contains_shared)
    }
}

fn offsets(span: Span) -> Result<(usize, usize)> {
    Ok((
        span.start.byte_offset().context("Missing YAML offset")?,
        span.end.byte_offset().context("Missing YAML offset")?,
    ))
}

fn read<'a>(
    events: &mut impl Iterator<Item = (Event<'a>, Span)>,
    event: Event<'a>,
    span: Span,
    depth: usize,
) -> Result<Node> {
    ensure!(
        depth <= meow_common::yaml::MAX_DEPTH,
        "YAML is too deeply nested"
    );
    let (start, end) = offsets(span)?;
    let mut node = Node {
        entry: start,
        start,
        end,
        ..Default::default()
    };
    let map = matches!(event, Event::MappingStart(..));
    match event {
        Event::Alias(_) => node.shared = true,
        Event::Scalar(_, _, anchor, tag) => node.shared = anchor != 0 || tag.is_some(),
        Event::SequenceStart(style, anchor, tag) | Event::MappingStart(style, anchor, tag) => {
            node.shared = anchor != 0 || tag.is_some();
            node.flow = style == StructureStyle::Flow;
            loop {
                let (event, span) = events.next().context("Incomplete YAML collection")?;
                if matches!(event, Event::MappingEnd | Event::SequenceEnd) {
                    if node.flow {
                        node.end = offsets(span)?.1;
                    }
                    break;
                }
                let child = if map {
                    let Event::Scalar(key, _, 0, None) = event else {
                        bail!("Edit complex or shared keys in YAML")
                    };
                    let (value, loc) = events.next().context("Missing YAML value")?;
                    let mut child = read(events, value, loc, depth + 1)?;
                    child.entry = offsets(span)?.0;
                    child.key = Some(key.into_owned());
                    child
                } else {
                    read(events, event, span, depth + 1)?
                };
                node.end = child.end;
                node.children.push(child);
            }
        }
        _ => bail!("Unexpected YAML document boundary"),
    }
    Ok(node)
}

fn locations(yaml: &str) -> Result<Node> {
    // The typed parse runs first, including duplicate, depth and document
    // checks. Skip presentation-only events without enabling a crate feature.
    let mut events = Parser::new_from_str(yaml).filter_map(|event| match event {
        Ok((Event::StreamStart | Event::DocumentStart(..), _)) => None,
        Ok(pair) => Some(pair),
        Err(_) => Some((Event::StreamEnd, Span::default())),
    });
    let (event, span) = events.next().context("Empty YAML document")?;
    read(&mut events, event, span, 0)
}

pub(super) fn check_movable(yaml: &str) -> Result<()> {
    let root = locations(yaml)?;
    ensure!(
        !root.shared
            && !root.children.iter().any(|child| matches!(
                child.key.as_deref(),
                Some(
                    "proxies"
                        | "proxy-groups"
                        | "rules"
                        | "sub-rules"
                        | "rule-providers"
                        | "proxy-providers"
                )
            ) && child.contains_shared()),
        "Expand YAML anchors, aliases and tags before merging"
    );
    Ok(())
}

// Conservative plain scalars keep generated flow collections readable.
// Quote potential numbers, booleans, nulls, YAML syntax and multiline data.
fn scalar(s: &str) -> String {
    if s.starts_with(|c: char| c.is_alphabetic())
        && s.chars().all(|c| c.is_alphanumeric() || "-_./".contains(c))
        && !matches!(
            s.to_ascii_lowercase().as_str(),
            "true" | "false" | "null" | "on" | "off" | "yes" | "no"
        )
    {
        s.to_owned()
    } else {
        Value::String(s.into()).to_string()
    }
}

fn inline(value: &Value) -> String {
    match value {
        Value::String(s) => scalar(s),
        Value::Array(a) => format!("[{}]", a.iter().map(inline).collect::<Vec<_>>().join(", ")),
        Value::Object(m) => format!(
            "{{{}}}",
            m.iter()
                .map(|(k, v)| format!("{}: {}", scalar(k), inline(v)))
                .collect::<Vec<_>>()
                .join(", ")
        ),
        _ => value.to_string(),
    }
}

struct Writer<'a> {
    source: &'a str,
    newline: &'static str,
    edits: Vec<(Range<usize>, String)>,
    merging: bool,
}
impl Writer<'_> {
    fn line_start(&self, at: usize) -> usize {
        self.source[..at].rfind('\n').map_or(0, |p| p + 1)
    }
    fn line_end(&self, at: usize) -> usize {
        self.source[at..]
            .find('\n')
            .map_or(self.source.len(), |p| at + p + 1)
    }
    fn append(&mut self, node: &Node, items: Vec<String>, sequence: bool) -> Result<()> {
        if items.is_empty() {
            return Ok(());
        }
        if node.flow {
            // Insert directly after the last value, before trailing comments or a comma.
            if let Some(last) = node.children.last() {
                // A form may remove the final option and add another in the
                // same save. Insert at the beginning, outside its deletion.
                if self.edits.last().is_some_and(|(range, replacement)| {
                    replacement.is_empty() && range.start == last.entry && range.end >= last.end
                }) {
                    let pos = node.start + 1;
                    self.edits
                        .push((pos..pos, format!("{}, ", items.join(", "))));
                    return Ok(());
                }
            }
            let (pos, sep) = node
                .children
                .last()
                .map_or((node.start + 1, ""), |v| (v.end, ", "));
            self.edits
                .push((pos..pos, format!("{sep}{}", items.join(", "))));
        } else {
            let first = node
                .children
                .first()
                .context("Missing collection indentation")?;
            let line = self.line_start(first.entry);
            let indent = if sequence {
                self.source[line..first.entry]
                    .rfind('-')
                    .context("Ambiguous YAML sequence indentation")?
            } else {
                first.entry - line
            };
            let pos = self.line_end(node.end);
            let marker = if sequence { "- " } else { "" };
            let mut addition = String::new();
            if !self.source[..pos].ends_with('\n')
                && !self.edits.iter().any(|(r, _)| r.start == pos)
            {
                addition.push_str(self.newline);
            }
            for item in items {
                addition.push_str(&" ".repeat(indent));
                addition.push_str(marker);
                addition.push_str(&item);
                addition.push_str(self.newline);
            }
            self.edits.push((pos..pos, addition));
        }
        Ok(())
    }

    fn remove(&mut self, parent: &Node, i: usize) -> Result<()> {
        let child = &parent.children[i];
        ensure!(
            !child.contains_shared(),
            "Cannot remove a shared YAML value"
        );
        let next = parent.children.get(i + 1);
        let range = if parent.flow {
            // A trailing comma is legal in flow collections.
            let end = next.map_or(parent.end - 1, |v| v.entry);
            let tail = &self.source[child.end..end];
            ensure!(
                !tail.contains('#'),
                "Edit this commented collection in YAML"
            );
            child.entry..end
        } else {
            let line = self.line_start(child.entry);
            if child.key.is_some() {
                if !self.source[line..child.entry].trim().is_empty() {
                    child.entry..next.context("Cannot remove the last mapping key")?.entry
                } else if let Some((prev, text)) = self.edits.last_mut() {
                    if text.is_empty() && prev.end == child.entry && line < child.entry {
                        prev.end = next.context("Cannot remove the last mapping key")?.entry;
                        return Ok(());
                    }
                    line..self.line_end(child.end)
                } else {
                    line..self.line_end(child.end)
                }
            } else {
                line..self.line_end(child.end)
            }
        };
        self.edits.push((range, String::new()));
        Ok(())
    }

    // Reordering rules by changing values in place would move a fallback's
    // inline comment to a new policy. Reuse each original line as a unit.
    fn merge_rules(&mut self, node: &Node, before: &[Value], after: &[Value]) -> Result<()> {
        ensure!(
            !node.contains_shared(),
            "Expand shared rules before merging"
        );
        let start = self.line_start(node.start);
        let end = self.line_end(node.end);
        let mut pos = start;
        let mut original = HashMap::new();
        for (row, rule) in node.children.iter().zip(before) {
            let next = self.line_end(row.end);
            let line = self
                .source
                .get(pos..next)
                .context("Ambiguous rule location")?;
            original.entry(rule).or_insert(line);
            pos = next;
        }
        let prefix = &self.source[start..node.start];
        ensure!(prefix.trim().is_empty(), "Ambiguous rule indentation");
        let mut text = String::new();
        for rule in after {
            if let Some(line) = original.get(rule) {
                text.push_str(line);
            } else {
                text.push_str(prefix);
                text.push_str("- ");
                text.push_str(&inline(rule));
            }
            if !text.ends_with('\n') {
                text.push_str(self.newline);
            }
        }
        self.edits.push((start..end, text));
        Ok(())
    }

    fn diff(&mut self, node: &Node, before: &Value, after: &Value) -> Result<()> {
        if before == after {
            return Ok(());
        }
        ensure!(
            !node.shared,
            "Cannot edit a YAML anchor, alias or tagged value"
        );
        ensure!(
            self.source.get(node.start..node.end).is_some(),
            "Invalid YAML span"
        );
        match (before, after) {
            (Value::Object(a), Value::Object(b)) if !b.is_empty() => {
                ensure!(node.children.len() == a.len(), "Ambiguous YAML mapping");
                for (i, child) in node.children.iter().enumerate() {
                    let k = child.key.as_ref().context("Missing YAML key")?;
                    let old = a.get(k).context("Ambiguous YAML key")?;
                    if let Some(new) = b.get(k) {
                        self.diff(child, old, new)?;
                    } else {
                        self.remove(node, i)?;
                    }
                }
                let items = b
                    .iter()
                    .filter(|(k, _)| !a.contains_key(*k))
                    .map(|(k, v)| format!("{}: {}", scalar(k), inline(v)))
                    .collect();
                self.append(node, items, false)?;
            }
            (Value::Array(a), Value::Array(b)) if !b.is_empty() => {
                ensure!(node.children.len() == a.len(), "Ambiguous YAML sequence");
                if self.merging && !node.flow && node.key.as_deref() == Some("rules") {
                    return self.merge_rules(node, a, b);
                }
                for (i, (child, old)) in node.children.iter().zip(a).enumerate() {
                    if let Some(new) = b.get(i) {
                        self.diff(child, old, new)?;
                    } else {
                        self.remove(node, i)?;
                    }
                }
                self.append(node, b.iter().skip(a.len()).map(inline).collect(), true)?;
            }
            _ => {
                ensure!(
                    !node.contains_shared(),
                    "Cannot replace a shared YAML value"
                );
                let mut range = node.start..node.end;
                let source = &self.source[range.clone()];
                let mut encoded = inline(after);
                if node.start == node.end && before.is_null() {
                    // A missing value's synthetic null is marked at its colon.
                    ensure!(
                        self.source[node.start..].starts_with(':'),
                        "Ambiguous empty YAML value"
                    );
                    range = node.start + 1..node.start + 1;
                    encoded.insert(0, ' ');
                } else if let Some(value) = after.as_str() {
                    if source.starts_with('"') {
                        encoded = after.to_string();
                    } else if source.starts_with('\'') && !value.contains(['\n', '\r']) {
                        encoded = format!("'{}'", value.replace('\'', "''"));
                    } else if before.as_str() == Some(source)
                        && source.contains(',')
                        && !value.contains(['\n', '\r'])
                        && !value.contains(": ")
                        && !value.contains(" #")
                    {
                        encoded = value.into();
                    }
                }
                self.edits.push((range, encoded));
            }
        }
        Ok(())
    }

    fn finish(mut self) -> Result<String> {
        self.edits
            .sort_by_key(|(range, _)| (range.start, range.end));
        let mut result = String::with_capacity(self.source.len());
        let mut pos = 0;
        for (range, text) in self.edits {
            result.push_str(
                self.source
                    .get(pos..range.start)
                    .context("Overlapping YAML edits")?,
            );
            result.push_str(&text);
            pos = range.end;
        }
        result.push_str(self.source.get(pos..).context("Invalid YAML span")?);
        Ok(result)
    }
}

pub(super) fn write(source: &str, before: &Value, after: &Value, merging: bool) -> Result<String> {
    let root = locations(source)?;
    let mut writer = Writer {
        source,
        newline: if source.contains("\r\n") {
            "\r\n"
        } else {
            "\n"
        },
        edits: vec![],
        merging,
    };
    writer.diff(&root, before, after)?;
    let output = writer.finish()?;
    ensure!(
        profile(&output)? == *after,
        "Could not preserve this YAML structure. Edit the profile in YAML."
    );
    Ok(output)
}
