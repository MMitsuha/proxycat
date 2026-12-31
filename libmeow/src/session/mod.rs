//! The packet tunnel owns one prepared or running engine. The controller
//! and packet pump share its routing table; a failed rebuild can't publish it.
//! Startup and provider reconciliation adapted from meow-ios-ffi f72f3ec,
//! Copyright (c) 2026 Max Lv, MIT (see LICENSE.meow-ios).
mod lifecycle;
#[cfg(test)]
pub(crate) mod tests;

#[cfg(test)]
pub(crate) use lifecycle::prepare_session_for_test;
pub use lifecycle::{path, prepare, stop};

use crate::profile::{self, NetworkPlan, Settings};
use anyhow::Result;
use dashmap::DashMap;
use meow_api::log_stream::{LogBroadcastLayer, LogMessage};
use meow_config::{
    proxy_provider::ProxyProvider, proxy_provider_refresh::ProxyProviderRefreshSupervisor,
    raw::RawConfig, rule_provider::RuleProvider, rule_provider_refresh::RefreshSupervisor,
};
use meow_tunnel::Tunnel;
use parking_lot::{Mutex, RwLock};
use std::{
    collections::HashMap,
    path::PathBuf,
    sync::{
        atomic::{AtomicBool, AtomicU8},
        Arc, LazyLock, Once,
    },
    time::Duration,
};
use tokio::{sync::broadcast, task::JoinHandle};
use tokio_util::sync::CancellationToken;
use tracing_subscriber::{layer::SubscriberExt, Layer};

pub static LEVEL: AtomicU8 = AtomicU8::new(2);
static UPLINK: Mutex<Option<meow_common::OutboundIfaceGuard>> = Mutex::new(None);
static SESSION: Mutex<Option<Arc<Live>>> = Mutex::new(None);
static LOGS: LazyLock<broadcast::Sender<LogMessage>> = LazyLock::new(|| broadcast::channel(256).0);

pub struct Live {
    pub root: PathBuf,
    pub settings: RwLock<Settings>,
    pub tunnel: Tunnel,
    pub router: axum::Router,
    pub token: String,
    pub proxies: Arc<DashMap<String, Arc<ProxyProvider>>>,
    pub plan: NetworkPlan,
    pub stopped: AtomicBool,
    pub revoked: AtomicBool,
    pub shutdown: CancellationToken,
    log_tx: broadcast::Sender<LogMessage>,
    log_forwarder: Mutex<Option<JoinHandle<()>>>,
    active_modules: AtomicBool,
    revision: RwLock<profile::Revision>,
    raw: Arc<RwLock<RawConfig>>,
    rules: Arc<RwLock<HashMap<String, Arc<RuleProvider>>>>,
    rule_refresh: Arc<RefreshSupervisor>,
    proxy_refresh: Arc<ProxyProviderRefreshSupervisor>,
    registry: meow_proxy::dialer::ProxyRegistry,
    module_hash: RwLock<[u8; 32]>,
    checked_catalog: Mutex<Option<profile::CatalogStamp>>,
}

impl Drop for Live {
    fn drop(&mut self) {
        self.shutdown.cancel();
        if let Some(task) = self.log_forwarder.get_mut().take() {
            task.abort();
        }
    }
}

pub fn current() -> Option<Arc<Live>> {
    SESSION.lock().clone()
}

fn install_tracing() {
    static INIT: Once = Once::new();
    INIT.call_once(|| {
        let layer = LogBroadcastLayer { tx: LOGS.clone() }
            .with_filter(tracing_subscriber::filter::LevelFilter::DEBUG);
        let _ = tracing::subscriber::set_global_default(tracing_subscriber::registry().with(layer));
    });
}

fn health(tunnel: &Tunnel, raw: &RawConfig, enabled: bool) {
    let checks = if enabled {
        meow_config::extract_health_check_specs_with_default(
            raw.proxy_groups.as_deref().unwrap_or_default(),
            meow_config::effective_health_check_lazy(raw.health_check_lazy),
        )
    } else {
        Vec::new()
    };
    tunnel.reconcile_health_checks(&checks);
}

fn install_dns(tunnel: &Tunnel, dns: meow_config::DnsConfig) {
    if let Some(cell) = dns.respect_rules_cell {
        meow_tunnel::rules_dialer::publish(&cell, tunnel, dns.respect_rules_bootstrap);
    }
    meow_common::set_host_resolver(Arc::new(
        meow_dns::ResolverHostHook::new_with_proxy_resolver(
            dns.resolver.clone(),
            dns.proxy_resolver,
        ),
    ));
    tunnel.set_resolver(dns.resolver, dns.enabled);
}

struct TunnelGlobals {
    keepalive: meow_common::OutboundTcpKeepalive,
    idle: Option<Duration>,
    global_ua: Option<String>,
}

impl TunnelGlobals {
    fn resolve(raw: &RawConfig) -> Result<Self> {
        Ok(Self {
            keepalive: meow_config::resolve_outbound_tcp_keepalive(raw)?,
            idle: meow_config::resolve_tcp_idle_timeout(raw)?,
            global_ua: meow_config::validate_global_ua(raw.global_ua.as_deref())?
                .map(str::to_owned),
        })
    }
}

fn apply_tunnel_globals(tunnel: &Tunnel, raw: &RawConfig, globals: &TunnelGlobals) {
    meow_common::set_outbound_tcp_keepalive(globals.keepalive);
    meow_common::dial::set_tcp_concurrent(meow_config::effective_tcp_concurrent(
        raw.tcp_concurrent,
    ));
    meow_common::set_global_ua(globals.global_ua.as_deref());
    meow_proxy::health::set_unified_delay(raw.unified_delay.unwrap_or(false));
    tunnel.set_tcp_idle_timeout(globals.idle);
    tunnel.set_connection_notes(raw.connection_notes.unwrap_or(false));
    tunnel.set_allow_inbound_loopback(meow_config::effective_allow_inbound_loopback(
        raw.allow_inbound_loopback,
    ));
    tunnel.set_disallow_inbound_private(meow_config::effective_disallow_inbound_private(
        raw.disallow_inbound_private,
    ));
    tunnel.set_process_lookup_mode(raw.find_process_mode.unwrap_or_default());
}

// The controller can receive a reload before its first memory sample. Query
// the extension itself at admission time. Zero on an iOS device can mean the
// process has already exhausted its allowance. macOS has no such API.
fn headroom(reported: u64) -> u64 {
    let limit = if reported == 0 { u64::MAX } else { reported };
    #[cfg(all(target_os = "ios", not(target_abi = "sim")))]
    {
        unsafe extern "C" {
            fn os_proc_available_memory() -> usize;
        }
        // SAFETY: Apple's public os/proc.h function takes no arguments.
        limit.min(unsafe { os_proc_available_memory() } as u64)
    }
    #[cfg(not(all(target_os = "ios", not(target_abi = "sim"))))]
    {
        limit
    }
}
