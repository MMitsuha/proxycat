//! Admission shared by the editor and Network Extension. Only the extension
//! commits a prepared configuration. User YAML is never rewritten here.
mod parse;
mod snapshot;
#[cfg(test)]
mod tests;
mod verify;

pub use parse::parse;
pub(crate) use parse::{read_yaml, ParseError};
pub use snapshot::{
    catalog_stamp, load, module_digest, settings, unchanged, CatalogStamp, Revision,
};
pub(crate) use verify::{check_policies, ProviderChecks};
pub use verify::{targets, validate};

use serde::{Deserialize, Serialize};
use std::net::{IpAddr, Ipv4Addr, Ipv6Addr, SocketAddr};

pub(crate) const BUILTIN_POLICIES: [&str; 7] = [
    "DIRECT",
    "REJECT",
    "REJECT-DROP",
    "COMPATIBLE",
    "PASS",
    "PASS-RULE",
    "GLOBAL",
];

pub(crate) const LOG_LEVELS: [&str; 5] = ["debug", "info", "warning", "error", "silent"];

pub(crate) const CONTROLLER_KEYS: [&str; 9] = [
    "external-controller",
    "external-controller-tls",
    "external-controller-unix",
    "external-controller-pipe",
    "external-controller-cors",
    "external-ui",
    "external-ui-name",
    "external-ui-url",
    "secret",
];

pub(crate) fn is_comment_or_blank(line: &str) -> bool {
    let trimmed = line.trim();
    trimmed.is_empty() || trimmed.starts_with('#')
}

fn default_rule_provider_path(name: &str) -> String {
    format!("rule-providers/{name}.yaml")
}

fn default_proxy_provider_path(name: &str) -> String {
    format!("provider_{name}.yaml")
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct NetworkPlan {
    pub scoped: bool,
    pub ipv4: Vec<Route4>,
    pub ipv6: Vec<Route6>,
    pub hide_badge: bool,
    pub install_dns: bool,
    #[serde(skip_serializing)]
    pub loopback: Vec<IpAddr>,
    #[serde(skip_serializing)]
    pub dns: Vec<DnsRule>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
pub struct Route4 {
    address: Ipv4Addr,
    mask: Ipv4Addr,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
pub struct Route6 {
    address: Ipv6Addr,
    bits: u8,
}

#[derive(Clone, Deserialize, Debug, PartialEq, Eq)]
#[serde(default, rename_all = "camelCase")]
pub struct Settings {
    #[serde(rename = "activeProfileID")]
    pub active_id: String,
    pub disable_external_controller: bool,
    #[serde(rename = "hideVPNIcon")]
    pub hide_vpn_icon: bool,
    pub enable_auto_latency_test: bool,
    pub log_level: u8,
}

impl Default for Settings {
    fn default() -> Self {
        Self {
            active_id: String::new(),
            disable_external_controller: true,
            hide_vpn_icon: false,
            enable_auto_latency_test: true,
            log_level: 2,
        }
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct DnsRule {
    pub addr: SocketAddr,
    pub tcp: bool,
    pub udp: bool,
}
