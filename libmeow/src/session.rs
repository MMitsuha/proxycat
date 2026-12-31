//! The packet tunnel owns one prepared or running engine. The controller
//! and packet pump share its routing table; a failed rebuild can't publish it.
//! Startup and provider reconciliation adapted from meow-ios-ffi f72f3ec,
//! Copyright (c) 2026 Max Lv, MIT (see LICENSE.meow-ios).
use crate::{
    profile::{self, NetworkPlan, Settings},
    runtime,
};
use anyhow::{bail, ensure, Result};
use dashmap::DashMap;
use meow_api::{
    log_stream::{LogBroadcastLayer, LogMessage},
    ApiServer,
};
use meow_config::{
    proxy_provider::ProxyProvider, proxy_provider_refresh::ProxyProviderRefreshSupervisor,
    raw::RawConfig, rule_provider::RuleProvider, rule_provider_refresh::RefreshSupervisor,
};
use meow_tunnel::{TrackedTcp, Tunnel};
use parking_lot::{Mutex, RwLock};
use serde_json::Value;
use std::{
    collections::HashMap,
    path::{Path, PathBuf},
    sync::{
        atomic::{AtomicBool, AtomicU8, Ordering},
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

pub fn prepare(root: &Path, available: u64, https_grant: Option<&str>) -> Result<Value> {
    #[cfg(target_os = "macos")]
    ensure!(UPLINK.lock().is_some(), "No physical interface bound");
    prepare_session(root, available, https_grant)
}

fn prepare_session(root: &Path, available: u64, https_grant: Option<&str>) -> Result<Value> {
    let _guard = meow_api::routes::CONFIG_MUTATION.blocking_lock();
    ensure!(current().is_none(), "A tunnel is already active");
    install_tracing();
    let c = profile::load(root, headroom(available))?;
    let dir = root.join("Working");
    std::fs::create_dir_all(&dir)?;
    meow_common::set_home_dir(dir.clone());
    meow_config::set_external_plugins_allowed(false);
    meow_config::set_provider_fetch_deadline(Some(Duration::from_secs(15)));
    LEVEL.store(c.settings.log_level, Ordering::Release);
    let mut config = runtime().block_on(meow_config::build_config(c.raw, Some(&dir)))?;
    ensure!(
        config.dropped_providers.is_empty(),
        "Missing configuration provider"
    );
    profile::targets(
        &config.proxies,
        &config.rules,
        &config.sub_rules,
        &profile::ProviderChecks::startup(&config, &dir, &c.uncached_http_providers),
    )?;
    // Modules are local immutable Surge sources, never executable profile YAML.
    let base_count = config.rules.len();
    let (https, module_hash) = crate::surge::apply(
        root,
        &c.modules,
        &c.settings.active_id,
        https_grant,
        &config.proxies,
        &mut config.rules,
    )?;
    let active_modules = config.rules.len() > base_count;
    let keepalive = meow_config::resolve_outbound_tcp_keepalive(&config.raw)?;
    profile::unchanged(root, &c.revision)?;
    let _rt = runtime().enter();
    let tunnel = Tunnel::new_with_policy(
        config.dns.resolver_slot.clone(),
        config.direct_policy.clone(),
    );
    tunnel.set_selection_backing(config.selection.clone());
    tunnel.set_dns_outbound_cell(config.provider_dns_cell.clone());
    tunnel.set_dialer_registry(config.provider_dialer_registry.clone());
    tunnel.set_mode(config.general.mode);
    tunnel.set_process_lookup_mode(config.general.find_process_mode);
    tunnel.set_tcp_idle_timeout(config.general.tcp_idle_timeout);
    tunnel.set_connection_notes(config.general.connection_notes);
    meow_common::set_outbound_tcp_keepalive(keepalive);
    meow_common::dial::set_tcp_concurrent(config.general.tcp_concurrent);
    meow_proxy::health::set_unified_delay(config.raw.unified_delay.unwrap_or(false));
    tunnel.update_routing_with_https(
        config.proxies,
        config.rules,
        config.sub_rules,
        config.dialer_registry,
        https,
    );
    install_dns(&tunnel, config.dns);
    health(&tunnel, &config.raw, c.settings.enable_auto_latency_test);
    meow_tunnel::udp::spawn_nat_sweeper(
        &tunnel.inner().nat_table,
        meow_tunnel::udp::DEFAULT_UDP_IDLE,
        meow_tunnel::udp::DEFAULT_SWEEP_INTERVAL,
    );
    let proxies = Arc::new(DashMap::from_iter(config.proxy_providers));
    let rules = Arc::new(RwLock::new(config.rule_providers));
    let proxy_refresh = Arc::new(ProxyProviderRefreshSupervisor::default());
    let rule_refresh = Arc::new(RefreshSupervisor::default());
    rule_refresh.reconcile(&rules);
    proxy_refresh.reconcile(&proxies, config.raw.proxy_providers.as_ref());
    meow_config::proxy_provider::spawn_deferred_initial_fetches(&proxies);
    let raw = Arc::new(RwLock::new(config.raw));
    let token = uuid::Uuid::new_v4().simple().to_string();
    let (log_tx, _) = broadcast::channel::<LogMessage>(256);
    let shutdown = CancellationToken::new();
    let mut global_logs = LOGS.subscribe();
    let forward_tx = log_tx.clone();
    let forward_cancel = shutdown.clone();
    let log_forwarder = tokio::spawn(async move {
        loop {
            tokio::select! {
                biased;
                _ = forward_cancel.cancelled() => break,
                event = global_logs.recv() => match event {
                    Ok(msg) => {
                        if forward_cancel.is_cancelled() {
                            break;
                        }
                        let _ = forward_tx.send(msg);
                    }
                    Err(broadcast::error::RecvError::Lagged(_)) => {}
                    Err(broadcast::error::RecvError::Closed) => break,
                }
            }
        }
    });
    let router = ApiServer::new(
        tunnel.clone(),
        None,
        Some(token.clone()),
        meow_config::ApiCorsConfig {
            allow_origins: vec!["http://127.0.0.1:9090".into()],
            allow_private_network: false,
        },
        None,
        raw.clone(),
        Arc::new(meow_config::DiskConfigBaseline::new()),
        log_tx.clone(),
        proxies.clone(),
        rules.clone(),
        rule_refresh.clone(),
        proxy_refresh.clone(),
        vec![],
        Some(&dir.join("ui")),
        None,
        Arc::new(RwLock::new(None)),
        config.provider_dialer_registry.clone(),
        None,
        config.listeners.lan_acl_slot,
    )
    .router();
    let plan = serde_json::to_value(&c.plan)?;
    let live = Arc::new(Live {
        root: root.to_owned(),
        settings: RwLock::new(c.settings),
        tunnel,
        router,
        token,
        proxies,
        plan: c.plan,
        stopped: AtomicBool::new(false),
        revoked: AtomicBool::new(false),
        shutdown,
        log_tx,
        log_forwarder: Mutex::new(Some(log_forwarder)),
        active_modules: AtomicBool::new(active_modules),
        revision: RwLock::new(c.revision),
        raw,
        rules,
        rule_refresh,
        proxy_refresh,
        registry: config.provider_dialer_registry,
        module_hash: RwLock::new(module_hash),
        checked_catalog: Mutex::new(None),
    });
    *SESSION.lock() = Some(live);
    Ok(plan)
}

impl Live {
    pub fn subscribe_logs(&self) -> broadcast::Receiver<LogMessage> {
        self.log_tx.subscribe()
    }

    pub fn verify_revision(&self) -> Result<()> {
        profile::unchanged(&self.root, &self.revision.read())
    }

    pub fn refresh_level(&self) -> Result<()> {
        let level = profile::settings(&self.root)?.log_level;
        self.settings.write().log_level = level;
        LEVEL.store(level, Ordering::Release);
        Ok(())
    }

    // A failed ordinary edit keeps the current policy. When the host has
    // revoked a module we must not continue serving its old HTTPS sessions.
    fn has_live_grants(&self) -> bool {
        self.tunnel.route_snapshot().https.is_some() || self.active_modules.load(Ordering::Acquire)
    }

    pub fn check_grants(&self) {
        if !self.has_live_grants() {
            return;
        }
        if self.revoked.load(Ordering::Acquire) || self.stopped.load(Ordering::Acquire) {
            return;
        }
        let Ok(_lane) = meow_api::routes::CONFIG_MUTATION.try_lock() else {
            return;
        };
        let stamp = profile::catalog_stamp(&self.root).ok().flatten();
        if stamp.is_some() && stamp == *self.checked_catalog.lock() {
            return;
        }
        if profile::module_digest(&self.root, &self.settings.read().active_id).ok()
            == Some(*self.module_hash.read())
        {
            *self.checked_catalog.lock() = stamp;
            return;
        }
        // The UI can be suspended before its reload IPC is delivered.
        // Close the data path on a stale catalog, including a lost IPC.
        self.revoked.store(true, Ordering::Release);
        self.active_modules.store(false, Ordering::Release);
        self.shutdown.cancel();
        if let Some(task) = self.log_forwarder.lock().take() {
            task.abort();
        }
        {
            let _rt = runtime().enter();
            self.rule_refresh
                .commit_registry(&self.rules, HashMap::new());
            self.proxies.clear();
            self.proxy_refresh.reconcile(&self.proxies, None);
        }
        self.clear_capture();
        self.tunnel.reload_routing_with_https(
            HashMap::new(),
            Vec::new(),
            HashMap::new(),
            None,
            meow_proxy::dialer::ProxyRegistry::default(),
            None,
        );
        crate::packet_flow::revoke();
        self.tunnel.statistics().close_all_connections();
        self.tunnel.close_all_udp_sessions();
    }

    pub async fn reload(&self, available: u64, https_grant: Option<&str>) -> Result<()> {
        let _lane = meow_api::routes::CONFIG_MUTATION.lock().await;
        ensure!(
            !self.stopped.load(Ordering::Acquire) && !self.revoked.load(Ordering::Acquire),
            "Tunnel stopped"
        );
        let root = self.root.clone();
        let c = tokio::task::spawn_blocking(move || profile::load(&root, headroom(available)))
            .await??;
        if c.plan != self.plan {
            bail!("ROUTES_RECONNECT");
        }
        let mut raw = c.raw;
        if let Some(proxies) = raw.proxies.as_mut() {
            meow_config::ech_dns::preresolve_ech(proxies, true)
                .await
                .map_err(anyhow::Error::msg)?;
        }
        let mode = raw
            .mode
            .as_deref()
            .unwrap_or("rule")
            .parse::<meow_common::TunnelMode>()
            .map_err(|_| anyhow::anyhow!("Invalid mode"))?;
        let keepalive = meow_config::resolve_outbound_tcp_keepalive(&raw)?;
        let idle = meow_config::resolve_tcp_idle_timeout(&raw)?;
        let global_ua =
            meow_config::validate_global_ua(raw.global_ua.as_deref())?.map(str::to_owned);
        let providers = self
            .proxies
            .iter()
            .map(|e| (e.key().clone(), e.value().clone()))
            .collect();
        let slot = self.tunnel.resolver_slot();
        let selection = self.tunnel.selection_backing();
        let provider_dns = self.tunnel.dns_outbound_cell();
        let policy = self.tunnel.direct_policy_cell();
        let registry = self.registry.clone();
        let dir = self.root.join("Working");
        let (raw, rebuilt) = tokio::task::spawn_blocking(move || {
            let result = meow_config::rebuild_from_raw_runtime_with_policy(
                &raw,
                Some(&slot),
                &providers,
                Some(&dir),
                &registry,
                &selection,
                &provider_dns,
                Some(&policy),
                None,
            );
            (raw, result)
        })
        .await?;
        let mut cfg = rebuilt?;
        ensure!(
            cfg.dropped_providers.is_empty(),
            "Missing configuration provider"
        );
        profile::targets(
            &cfg.proxies,
            &cfg.rules,
            &cfg.sub_rules,
            &tokio::task::block_in_place(|| {
                profile::ProviderChecks::rebuilt(&raw, &cfg, &self.root.join("Working"))
            }),
        )?;
        let dns = meow_config::parse_dns_from_raw(
            &raw,
            Some(&self.root.join("Working")),
            &cfg.proxies,
            Some(&cfg.rule_providers),
            Some(&cfg.prefetched_payloads),
            Some(&self.tunnel.resolver()),
            Some(&cfg.dialer_registry),
        )
        .await?;
        let base_count = cfg.rules.len();
        let (https, hash) = crate::surge::apply(
            &self.root,
            &c.modules,
            &c.settings.active_id,
            https_grant,
            &cfg.proxies,
            &mut cfg.rules,
        )?;
        let active_modules = cfg.rules.len() > base_count;
        let cold = hash != *self.module_hash.read()
            || self.settings.read().active_id != c.settings.active_id;
        let change_web = self.settings.read().disable_external_controller
            != c.settings.disable_external_controller;
        let listener = if change_web {
            crate::control::bind_web(!c.settings.disable_external_controller).await?
        } else {
            None
        };
        profile::unchanged(&self.root, &c.revision)?;
        ensure!(
            !self.stopped.load(Ordering::Acquire) && !self.revoked.load(Ordering::Acquire),
            "Tunnel stopped"
        );
        // All fallible work precedes publication. Reuse the live provider and
        // selection registries so refreshes cannot publish to a retired table.
        {
            let mut current = self.raw.write();
            let mut settings = self.settings.write();
            meow_common::set_outbound_tcp_keepalive(keepalive);
            meow_common::dial::set_tcp_concurrent(meow_config::effective_tcp_concurrent(
                raw.tcp_concurrent,
            ));
            meow_common::set_global_ua(global_ua.as_deref());
            meow_proxy::health::set_unified_delay(raw.unified_delay.unwrap_or(false));
            self.tunnel.set_tcp_idle_timeout(idle);
            self.tunnel
                .set_connection_notes(raw.connection_notes.unwrap_or(false));
            self.tunnel
                .set_allow_inbound_loopback(meow_config::effective_allow_inbound_loopback(
                    raw.allow_inbound_loopback,
                ));
            self.tunnel.set_disallow_inbound_private(
                meow_config::effective_disallow_inbound_private(raw.disallow_inbound_private),
            );
            self.tunnel
                .set_process_lookup_mode(raw.find_process_mode.unwrap_or_default());
            self.tunnel.selection_backing().commit(true);
            install_dns(&self.tunnel, dns);
            if cold {
                self.clear_capture();
                self.tunnel.reload_routing_with_https(
                    cfg.proxies,
                    cfg.rules,
                    cfg.sub_rules,
                    Some(mode),
                    cfg.dialer_registry,
                    https,
                );
                self.tunnel.close_all_udp_sessions();
            } else {
                self.tunnel.set_mode(mode);
                self.tunnel.update_routing_with_https(
                    cfg.proxies,
                    cfg.rules,
                    cfg.sub_rules,
                    cfg.dialer_registry,
                    https,
                );
            }
            self.rule_refresh
                .commit_registry(&self.rules, cfg.rule_providers);
            meow_api::routes::commit_proxy_providers(
                &self.proxies,
                &cfg.proxy_providers,
                true,
                raw.proxy_providers.as_ref(),
                &self.proxy_refresh,
            );
            health(&self.tunnel, &raw, c.settings.enable_auto_latency_test);
            LEVEL.store(c.settings.log_level, Ordering::Release);
            *self.revision.write() = c.revision;
            *self.module_hash.write() = hash;
            *self.checked_catalog.lock() = None;
            self.active_modules.store(active_modules, Ordering::Release);
            *settings = c.settings;
            *current = raw;
        }
        if change_web {
            crate::control::change_web(listener).await;
        }
        Ok(())
    }

    fn clear_capture(&self) {
        let cap = &self.tunnel.inner().capture;
        if let Some(session) = cap.overview() {
            cap.clear(session.id);
        }
    }
}

pub fn path(uplink: Option<&str>, close: bool) -> Result<usize> {
    if let Some(name) = uplink {
        let mut guard = UPLINK.lock();
        ensure!(
            !name.trim().is_empty() && !name.starts_with("utun") && !name.starts_with("lo"),
            "Invalid physical interface"
        );
        // Even the same name may refer to a new index after a path change.
        // Keep the last committed binding until replacement succeeds.
        let next = meow_common::install_outbound_interface(name)?;
        next.commit();
        *guard = Some(next);
        return Ok(0);
    }
    let Some(live) = current() else { return Ok(0) };
    if close {
        let n = live
            .tunnel
            .flush_for_outbound_interface_change(TrackedTcp::Cancel, std::iter::empty());
        return Ok(n.tcp + n.udp);
    }
    live.tunnel.resolver().reset_connections();
    meow_dns::reset_pooled_connections();
    Ok(0)
}

pub fn stop() {
    let _guard = meow_api::routes::CONFIG_MUTATION.blocking_lock();
    if let Some(live) = SESSION.lock().take() {
        live.stopped.store(true, Ordering::Release);
        live.shutdown.cancel();
        let forwarder = live.log_forwarder.lock().take();
        runtime().block_on(async {
            live.rule_refresh
                .commit_registry(&live.rules, HashMap::new());
            live.proxies.clear();
            live.proxy_refresh.reconcile(&live.proxies, None);
            if let Some(task) = forwarder {
                task.abort();
                let _ = task.await;
            }
        });
        live.clear_capture();
        live.tunnel.reconcile_health_checks(&[]);
        live.tunnel.statistics().close_all_connections();
        live.tunnel.close_all_udp_sessions();
    }
    meow_common::clear_host_resolver();
    UPLINK.lock().take();
}

#[cfg(test)]
pub(crate) fn prepare_session_for_test(root: &Path) -> Result<Value> {
    prepare_session(root, 0, None)
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn prepared_routes_and_invalid_reload_are_transactional() {
        let _serial = crate::packet_flow::TEST_SERIAL.lock();
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path();
        std::fs::create_dir(root.join("Profiles")).unwrap();
        std::fs::write(
            root.join("runtime_settings.json"),
            r#"{"activeProfileID":"BB4BA329-3C2C-4F94-9FEE-E8BCDB7C1C3E"}"#,
        )
        .unwrap();
        std::fs::write(
            root.join("Profiles/index.json"),
            r#"[{"id":"BB4BA329-3C2C-4F94-9FEE-E8BCDB7C1C3E","fileName":"a.yaml"}]"#,
        )
        .unwrap();
        let source = root.join("Profiles/a.yaml");
        std::fs::write(&source, "rules: ['MATCH,DIRECT']").unwrap();
        for interface in ["", "utun42", "lo0", "no-such-interface-12345"] {
            assert!(path(Some(interface), false).is_err());
            assert!(UPLINK.lock().is_none());
        }
        #[cfg(target_os = "macos")]
        assert_eq!(
            prepare(root, 0, None).unwrap_err().to_string(),
            "No physical interface bound"
        );
        assert_eq!(
            prepare_session(root, 1, None).unwrap_err().to_string(),
            "RELOAD_MEMORY"
        );
        assert!(current().is_none());
        // Exercise the session without a device, route changes or a real binding.
        let plan = prepare_session(root, 0, None).unwrap();
        assert_eq!(plan["installDns"], true);
        assert_eq!(plan["scoped"], false);
        let live = current().unwrap();
        crate::control::start(live.clone()).unwrap();
        live.tunnel.statistics().add_upload(1234);
        let detail = crate::control::dispatch("sample", &serde_json::json!({})).unwrap();
        assert_eq!(detail["upTotal"], 1234);
        let get = |path: &str| {
            crate::control::dispatch(
                "ipc",
                &serde_json::json!({"root":root,"path":path,"method":"GET"}),
            )
            .unwrap()
        };
        for path in [
            "/proxies",
            "/connections",
            "/rules",
            "/proxycat/status",
            "/proxycat/applied-profile",
            "/capture",
        ] {
            assert_eq!(get(path)["status"], 200, "{path}");
        }
        use tower::ServiceExt;
        let resp = runtime()
            .block_on(
                live.router.clone().oneshot(
                    axum::http::Request::get("/capture")
                        .body(axum::body::Body::empty())
                        .unwrap(),
                ),
            )
            .unwrap();
        assert_eq!(resp.status(), 401);
        use base64::{engine::general_purpose::STANDARD, Engine as _};
        let applied = || {
            STANDARD
                .decode(get("/proxycat/applied-profile")["body"].as_str().unwrap())
                .unwrap()
        };
        let saved = live.tunnel.route_snapshot();
        let first = "BB4BA329-3C2C-4F94-9FEE-E8BCDB7C1C3E";
        let second = "C762813C-00FF-48CA-9AB4-9D996A409CD7";
        let unchanged = || {
            assert!(Arc::ptr_eq(&saved, &live.tunnel.route_snapshot()));
            assert_eq!(live.settings.read().active_id, first);
            assert_eq!(applied(), first.as_bytes());
            assert_eq!(serde_json::to_value(&live.plan).unwrap(), plan);
        };
        live.verify_revision().unwrap();
        std::fs::write(
            root.join("Profiles/index.json"),
            serde_json::json!([
                {"id": first, "fileName":"a.yaml"}, {"id":second, "fileName":"b.yaml"}
            ])
            .to_string(),
        )
        .unwrap();
        std::fs::write(
            root.join("runtime_settings.json"),
            serde_json::json!({"activeProfileID":second}).to_string(),
        )
        .unwrap();
        let source = root.join("Profiles/b.yaml");
        assert!(live.verify_revision().is_err());
        std::fs::write(&source, "rules: ['MATCH,no-such-target']").unwrap();
        assert!(runtime().block_on(live.reload(0, None)).is_err());
        unchanged();
        std::fs::write(
            &source,
            "global-ua: \"bad\\r\\nua\"\nrules: ['MATCH,REJECT']",
        )
        .unwrap();
        assert!(runtime().block_on(live.reload(0, None)).is_err());
        unchanged();
        std::fs::write(
            &source,
            "tun: {loopback-address: [10.7.0.1]}\nrules: ['MATCH,REJECT']",
        )
        .unwrap();
        assert_eq!(
            runtime()
                .block_on(live.reload(0, None))
                .unwrap_err()
                .to_string(),
            "ROUTES_RECONNECT"
        );
        unchanged();
        std::fs::write(
            &source,
            "tun: {dns-mode: disabled}\nrules: ['MATCH,REJECT']",
        )
        .unwrap();
        assert_eq!(
            runtime()
                .block_on(live.reload(0, None))
                .unwrap_err()
                .to_string(),
            "ROUTES_RECONNECT"
        );
        unchanged();
        // The raw YAML fits, but its estimated expansion plus headroom does not.
        let large = format!("rules: ['MATCH,REJECT']\n#{}", "x".repeat(1 << 20));
        std::fs::write(&source, large).unwrap();
        assert_eq!(
            runtime()
                .block_on(live.reload(12 << 20, None))
                .unwrap_err()
                .to_string(),
            "RELOAD_MEMORY"
        );
        unchanged();
        std::fs::write(root.join("Working/cache.yaml"), vec![0; 1 << 20]).unwrap();
        std::fs::write(&source, "rule-providers: {local: {type: file, behavior: domain, path: cache.yaml}}\nrules: ['MATCH,REJECT']").unwrap();
        assert_eq!(
            runtime()
                .block_on(live.reload(10 << 20, None))
                .unwrap_err()
                .to_string(),
            "RELOAD_MEMORY"
        );
        unchanged();
        std::fs::write(&source, "rules: ['MATCH,REJECT']").unwrap();
        runtime().block_on(live.reload(12 << 20, None)).unwrap();
        assert!(!Arc::ptr_eq(&saved, &live.tunnel.route_snapshot()));
        assert_eq!(live.settings.read().active_id, second);
        assert_eq!(applied(), second.as_bytes());
        live.verify_revision().unwrap();
        let modules = root.join("surge.json");
        let post = |path: &str, payload: &[u8]| {
            crate::control::dispatch(
                "ipc",
                &serde_json::json!({
                    "root":root, "path":path, "method":"POST", "body":STANDARD.encode(payload)
                }),
            )
            .unwrap()
        };
        let decode = |response: Value| -> Value {
            assert_eq!(response["status"], 200, "{response}");
            let data = STANDARD.decode(response["body"].as_str().unwrap()).unwrap();
            serde_json::from_slice(&data).unwrap()
        };
        std::fs::create_dir_all(root.join("Private")).unwrap();
        let cert = crate::identity::identity(root, true).unwrap();
        let mut record = serde_json::json!({
            "id": first, "enabled":true, "allowPolicy":true, "allowHTTPS":true,
            "caFingerprint":cert["sha256"],
            "source": "[Rule]\nDOMAIN,example.test,DIRECT\n[MITM]\nhostname = api.example.test"
        });
        let write =
            |item: &Value| std::fs::write(&modules, serde_json::to_vec(&[item]).unwrap()).unwrap();
        let grant = |profile: &str, item: &Value| {
            crate::surge::dispatch(
                "surge.grant",
                &serde_json::json!({
                    "profileID":profile, "catalog":[item], "caFingerprint":cert["sha256"]
                }),
                root,
            )
            .unwrap()
            .as_str()
            .unwrap()
            .to_owned()
        };
        let wrong_profile = grant(first, &record);
        let mut previous = record.clone();
        previous["source"] = serde_json::json!("[MITM]\nhostname = previous.test");
        let stale = grant(second, &previous);
        let verified = grant(second, &record);
        let approved = record.clone();
        write(&record);
        // Swift reviewed a routing-only snapshot, but the disk candidate
        // now contains an HTTPS module. Never publish it without fresh trust.
        let routing = live.tunnel.route_snapshot();
        for invalid in ["", wrong_profile.as_str(), stale.as_str()] {
            assert_eq!(post("/proxycat/reload", invalid.as_bytes())["status"], 409);
            assert!(Arc::ptr_eq(&routing, &live.tunnel.route_snapshot()));
            assert!(live.tunnel.route_snapshot().https.is_none());
        }
        assert_eq!(post("/proxycat/reload", verified.as_bytes())["status"], 204);
        assert!(live.tunnel.route_snapshot().https.is_some());
        let session = decode(post("/capture", br#"{"host":"api.example.test"}"#));
        let id = session["id"].as_str().unwrap();
        assert_eq!(decode(get("/capture"))["id"], id);
        assert!(decode(get("/scripts/logs")).is_array());
        let stop_path = format!("/capture/{id}/stop");
        assert!(decode(post(&stop_path, b""))["stopped"].is_string());
        live.check_grants();
        assert!(!live.revoked.load(Ordering::Acquire));
        record["name"] = serde_json::json!("renamed");
        write(&record);
        live.check_grants();
        assert!(!live.revoked.load(Ordering::Acquire));
        record["source"] = serde_json::json!("[Rule]\nDOMAIN,example.test,DIRECT");
        record["allowHTTPS"] = serde_json::json!(false);
        write(&record);
        runtime().block_on(live.reload(0, None)).unwrap();
        assert!(live.tunnel.route_snapshot().https.is_none());
        assert_eq!(decode(get("/capture")), Value::Null);
        std::fs::write(&modules, "[]").unwrap();
        // The production watcher deliberately yields to an active mutation.
        // Other tests can hold the kernel's process-wide offline validation
        // lock, so exercise repeat checks until the watcher gets a turn.
        let deadline = std::time::Instant::now() + Duration::from_secs(10);
        while crate::control::dispatch("grants", &Value::Null).unwrap() == true {
            assert!(
                std::time::Instant::now() < deadline,
                "grant check did not run"
            );
            std::thread::sleep(Duration::from_millis(10));
        }
        assert!(live.revoked.load(Ordering::Acquire));
        assert!(live.tunnel.route_snapshot().https.is_none());
        assert!(live.tunnel.route_snapshot().rules.is_empty());
        assert!(runtime().block_on(live.reload(0, None)).is_err());
        crate::control::stop();
        stop();
        stop();
        assert!(current().is_none());

        // Reuse the same real temporary identity and the two selected profiles
        // to verify the start path independently of the running session.
        write(&approved);
        for invalid in [None, Some(wrong_profile.as_str()), Some(stale.as_str())] {
            assert!(prepare_session(root, 0, invalid)
                .unwrap_err()
                .to_string()
                .contains("HTTPS approval changed"));
            assert!(current().is_none());
        }
        prepare_session(root, 0, Some(&verified)).unwrap();
        assert!(current().unwrap().tunnel.route_snapshot().https.is_some());
        stop();
    }

    #[test]
    fn check_grants_revocation_clears_route_table_https_and_ingress() {
        extern "C" fn discard(_: u64, _: *const u8, _: usize) {}
        let _serial = crate::packet_flow::TEST_SERIAL.lock();
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path();
        let profile_id = "BB4BA329-3C2C-4F94-9FEE-E8BCDB7C1C3E";
        std::fs::create_dir(root.join("Profiles")).unwrap();
        std::fs::create_dir(root.join("Private")).unwrap();
        std::fs::write(
            root.join("runtime_settings.json"),
            serde_json::json!({"activeProfileID": profile_id}).to_string(),
        )
        .unwrap();
        std::fs::write(
            root.join("Profiles/index.json"),
            serde_json::json!([{"id": profile_id, "fileName": "a.yaml"}]).to_string(),
        )
        .unwrap();
        std::fs::write(root.join("Profiles/a.yaml"), "rules: ['MATCH,DIRECT']").unwrap();
        let cert = crate::identity::identity(root, true).unwrap();
        let module = serde_json::json!({
            "id": "C762813C-00FF-48CA-9AB4-9D996A409CD7",
            "enabled": true,
            "allowPolicy": true,
            "allowHTTPS": true,
            "caFingerprint": cert["sha256"],
            "source": "[Rule]\nDOMAIN,example.test,REJECT\n[MITM]\nhostname = api.example.test"
        });
        let modules = root.join("surge.json");
        std::fs::write(&modules, serde_json::to_vec(&[&module]).unwrap()).unwrap();
        let grant = crate::surge::dispatch(
            "surge.grant",
            &serde_json::json!({
                "profileID": profile_id,
                "catalog": [&module],
                "caFingerprint": cert["sha256"]
            }),
            root,
        )
        .unwrap()
        .as_str()
        .unwrap()
        .to_owned();

        prepare_session(root, 0, Some(&grant)).unwrap();
        let live = current().unwrap();
        assert!(live.tunnel.route_snapshot().https.is_some());
        assert_eq!(live.tunnel.route_snapshot().rules.len(), 2);

        crate::packet_flow::start(live.tunnel.clone(), live.plan.clone(), 1, discard).unwrap();
        // Minimal valid 20-byte IPv4 header (version 4, IHL 5, total length 20).
        let frame = [
            0x45, 0, 0, 20, 0, 0, 0, 0, 64, 17, 0, 0, 198, 18, 0, 1, 198, 18, 0, 2,
        ];
        assert!(crate::packet_flow::ingest(1, &frame));

        std::fs::write(&modules, "[]").unwrap();
        let deadline = std::time::Instant::now() + Duration::from_secs(10);
        while !live.revoked.load(Ordering::Acquire) {
            live.check_grants();
            if live.revoked.load(Ordering::Acquire) {
                break;
            }
            assert!(
                std::time::Instant::now() < deadline,
                "grant revocation check did not run"
            );
            std::thread::sleep(Duration::from_millis(10));
        }

        let snapshot = live.tunnel.route_snapshot();
        assert!(snapshot.https.is_none());
        assert!(snapshot.rules.is_empty());
        assert!(snapshot.proxies.is_empty());
        assert!(snapshot.sub_rules.is_empty());
        assert!(!crate::packet_flow::ingest(1, &frame));

        crate::packet_flow::stop();
        stop();
        assert!(current().is_none());
    }

    async fn read_http_head(stream: &mut tokio::net::TcpStream) -> String {
        use tokio::io::AsyncReadExt;
        let mut buf = Vec::new();
        let mut byte = [0u8; 1];
        while !buf.ends_with(b"\r\n\r\n") && buf.len() < 4096 {
            let n = stream.read(&mut byte).await.unwrap();
            assert!(n > 0, "unexpected EOF before HTTP headers");
            buf.push(byte[0]);
        }
        String::from_utf8_lossy(&buf).into_owned()
    }

    async fn open_logs_ws(addr: std::net::SocketAddr, token: &str) -> tokio::net::TcpStream {
        use tokio::io::AsyncWriteExt;
        let mut stream = tokio::net::TcpStream::connect(addr).await.unwrap();
        let req = format!(
            "GET /logs?token={token} HTTP/1.1\r\n\
             Host: 127.0.0.1\r\n\
             Upgrade: websocket\r\n\
             Connection: Upgrade\r\n\
             Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n\
             Sec-WebSocket-Version: 13\r\n\r\n"
        );
        stream.write_all(req.as_bytes()).await.unwrap();
        let head = read_http_head(&mut stream).await;
        assert!(head.starts_with("HTTP/1.1 101 "), "{head}");
        stream
    }

    async fn open_logs_chunked(addr: std::net::SocketAddr, token: &str) -> tokio::net::TcpStream {
        use tokio::io::AsyncWriteExt;
        let mut stream = tokio::net::TcpStream::connect(addr).await.unwrap();
        let req = format!(
            "GET /logs HTTP/1.1\r\n\
             Host: 127.0.0.1\r\n\
             Authorization: Bearer {token}\r\n\r\n"
        );
        stream.write_all(req.as_bytes()).await.unwrap();
        let head = read_http_head(&mut stream).await;
        assert!(head.starts_with("HTTP/1.1 200 "), "{head}");
        stream
    }

    async fn assert_closed_promptly(mut stream: tokio::net::TcpStream, label: &str) {
        use tokio::io::AsyncReadExt;
        let mut buf = [0u8; 256];
        let res = tokio::time::timeout(Duration::from_secs(2), async {
            loop {
                match stream.read(&mut buf).await {
                    Ok(0) | Err(_) => return true,
                    Ok(_) => continue,
                }
            }
        })
        .await;
        assert!(res.is_ok(), "{label} did not close promptly");
    }

    #[test]
    fn web_sockets_and_streams_terminate_on_change_web_stop_and_revocation() {
        let _serial = crate::packet_flow::TEST_SERIAL.lock();
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path();
        let id = "BB4BA329-3C2C-4F94-9FEE-E8BCDB7C1C3E";
        std::fs::create_dir(root.join("Profiles")).unwrap();
        std::fs::create_dir(root.join("Private")).unwrap();
        std::fs::write(
            root.join("runtime_settings.json"),
            serde_json::json!({"activeProfileID": id, "disableExternalController": true})
                .to_string(),
        )
        .unwrap();
        std::fs::write(
            root.join("Profiles/index.json"),
            serde_json::json!([{"id": id, "fileName": "a.yaml"}]).to_string(),
        )
        .unwrap();
        std::fs::write(root.join("Profiles/a.yaml"), "rules: ['MATCH,DIRECT']").unwrap();

        // 1) change_web(None) closes active WebSocket + chunked stream and frees the address
        //    immediately so rapid rebind does not hit EADDRINUSE.
        prepare_session(root, 0, None).unwrap();
        let live = current().unwrap();
        crate::control::start(live.clone()).unwrap();
        live.settings.write().disable_external_controller = false;
        // Start attached to an ephemeral localhost port to avoid host port-9090 conflicts.
        let addr = runtime().block_on(async {
            let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
            let addr = listener.local_addr().unwrap();
            crate::control::change_web(Some(listener)).await;
            let ws = open_logs_ws(addr, &live.token).await;
            let chunked = open_logs_chunked(addr, &live.token).await;
            crate::control::change_web(None).await;
            assert_closed_promptly(ws, "change_web(None) ws").await;
            assert_closed_promptly(chunked, "change_web(None) chunked").await;

            // Rapid toggle: rebinding the exact same addr must succeed immediately.
            let rebound = tokio::net::TcpListener::bind(addr)
                .await
                .expect("rebind after change_web(None) must not hit EADDRINUSE");
            crate::control::change_web(Some(rebound)).await;
            addr
        });

        // 2) control::stop() terminates active WebSocket + chunked stream immediately.
        let (ws2, chunked2) = runtime().block_on(async {
            (
                open_logs_ws(addr, &live.token).await,
                open_logs_chunked(addr, &live.token).await,
            )
        });
        crate::control::stop();
        runtime().block_on(async {
            assert_closed_promptly(ws2, "control::stop() ws").await;
            assert_closed_promptly(chunked2, "control::stop() chunked").await;
        });
        stop();

        // 3) check_grants() revocation terminates active WebSocket + chunked stream immediately.
        let cert = crate::identity::identity(root, true).unwrap();
        let module = serde_json::json!({
            "id": "C762813C-00FF-48CA-9AB4-9D996A409CD7",
            "enabled": true,
            "allowPolicy": true,
            "allowHTTPS": true,
            "caFingerprint": cert["sha256"],
            "source": "[Rule]\nDOMAIN,example.test,REJECT\n[MITM]\nhostname = api.example.test"
        });
        let modules = root.join("surge.json");
        std::fs::write(&modules, serde_json::to_vec(&[&module]).unwrap()).unwrap();
        let grant = crate::surge::dispatch(
            "surge.grant",
            &serde_json::json!({
                "profileID": id,
                "catalog": [&module],
                "caFingerprint": cert["sha256"]
            }),
            root,
        )
        .unwrap()
        .as_str()
        .unwrap()
        .to_owned();

        prepare_session(root, 0, Some(&grant)).unwrap();
        let live = current().unwrap();
        crate::control::start(live.clone()).unwrap();
        live.settings.write().disable_external_controller = false;
        let (ws3, chunked3) = runtime().block_on(async {
            let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
            let addr = listener.local_addr().unwrap();
            crate::control::change_web(Some(listener)).await;
            (
                open_logs_ws(addr, &live.token).await,
                open_logs_chunked(addr, &live.token).await,
            )
        });
        std::fs::write(&modules, "[]").unwrap();
        let deadline = std::time::Instant::now() + Duration::from_secs(10);
        while !live.revoked.load(Ordering::Acquire) {
            live.check_grants();
            if live.revoked.load(Ordering::Acquire) {
                break;
            }
            assert!(std::time::Instant::now() < deadline);
            std::thread::sleep(Duration::from_millis(10));
        }
        runtime().block_on(async {
            assert_closed_promptly(ws3, "check_grants() ws").await;
            assert_closed_promptly(chunked3, "check_grants() chunked").await;
        });
        crate::control::stop();
        stop();
    }

    #[test]
    fn per_session_logs_do_not_leak_across_sessions_and_stop_drains_supervisors() {
        let _serial = crate::packet_flow::TEST_SERIAL.lock();
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path();
        let work = root.join("Working");
        let id = "BB4BA329-3C2C-4F94-9FEE-E8BCDB7C1C3E";
        std::fs::create_dir_all(root.join("Profiles")).unwrap();
        std::fs::create_dir_all(&work).unwrap();
        std::fs::write(
            root.join("runtime_settings.json"),
            serde_json::json!({"activeProfileID": id, "disableExternalController": true})
                .to_string(),
        )
        .unwrap();
        std::fs::write(
            root.join("Profiles/index.json"),
            serde_json::json!([{"id": id, "fileName": "a.yaml"}]).to_string(),
        )
        .unwrap();
        std::fs::write(work.join("rules.yaml"), "payload: ['example.org']").unwrap();
        std::fs::write(
            work.join("nodes.yaml"),
            "proxies:\n  - {name: P1, type: direct}\n",
        )
        .unwrap();
        std::fs::write(
            root.join("Profiles/a.yaml"),
            r#"
rule-providers:
  local-rules:
    type: file
    behavior: domain
    path: rules.yaml
    interval: 60
proxy-providers:
  local-proxies:
    type: file
    path: nodes.yaml
    interval: 60
    health-check:
      enable: true
      url: 'http://127.0.0.1:1/hc'
      interval: 60
rules:
  - RULE-SET,local-rules,DIRECT
  - MATCH,DIRECT
"#,
        )
        .unwrap();

        prepare_session(root, 0, None).unwrap();
        let live1 = current().unwrap();
        assert_eq!(live1.rules.read().len(), 1);
        assert_eq!(live1.proxies.len(), 1);
        let mut rx1 = live1.subscribe_logs();

        // Session 1 receives its own logs while live.
        tracing::info!("session-1-live-marker");
        let saw_s1 = runtime().block_on(async {
            tokio::time::timeout(Duration::from_secs(2), async {
                while let Ok(msg) = rx1.recv().await {
                    if msg.payload.contains("session-1-live-marker") {
                        return true;
                    }
                }
                false
            })
            .await
            .unwrap_or(false)
        });
        assert!(saw_s1, "Session 1 must receive its own logs");

        // Stop Session 1: supervisors and registries must drain immediately.
        stop();
        assert!(live1.shutdown.is_cancelled());
        assert!(live1.rules.read().is_empty());
        assert!(live1.proxies.is_empty());

        // Start Session 2 while an old Session 1 receiver (and even Arc<Live>) still exists.
        prepare_session(root, 0, None).unwrap();
        let live2 = current().unwrap();
        let mut rx2 = live2.subscribe_logs();
        tracing::info!("session-2-secret-marker");

        let saw_s2 = runtime().block_on(async {
            tokio::time::timeout(Duration::from_secs(2), async {
                while let Ok(msg) = rx2.recv().await {
                    if msg.payload.contains("session-2-secret-marker") {
                        return true;
                    }
                }
                false
            })
            .await
            .unwrap_or(false)
        });
        assert!(saw_s2, "Session 2 must receive its own logs");

        // Session 1's receiver must NEVER observe Session 2's log message.
        let leaked_to_s1 = runtime().block_on(async {
            tokio::time::timeout(Duration::from_millis(200), async {
                while let Ok(msg) = rx1.recv().await {
                    if msg.payload.contains("session-2-secret-marker") {
                        return true;
                    }
                }
                false
            })
            .await
            .unwrap_or(false)
        });
        assert!(
            !leaked_to_s1,
            "Session 2 log leaked into Session 1 receiver"
        );

        drop(live1);
        stop();
    }
}
