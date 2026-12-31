//! Reuse the kernel rule objects for local simulation. Keep locations in the
//! submitted YAML, not an intermediate serialized RawConfig.
mod doctor;
mod simulate;
mod syntax;
#[cfg(test)]
mod tests;

pub(crate) use syntax::RuleSyntax;

use anyhow::{bail, Context, Result};
use serde_json::Value;
use std::path::Path;

pub fn dispatch(op: &str, args: &Value, root: &Path) -> Result<Value> {
    let yaml = args["yaml"].as_str().context("Missing YAML")?;
    match op {
        "rules.simulate" => simulate::simulate(yaml, args, root),
        "rules.doctor" => doctor::doctor(yaml, args),
        "rules.location" => syntax::location(yaml, args),
        _ => bail!("Unsupported rule operation"),
    }
}
