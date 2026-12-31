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
use tokio::sync::broadcast;
use tracing_subscriber::{layer::SubscriberExt, Layer};

pub static LEVEL: AtomicU8 = AtomicU8::new(2);
static UPLINK: Mutex<Option<meow_common::OutboundIfaceGuard>> = Mutex::new(None);
static SESSION: Mutex<Option<Arc<Live>>> = Mutex::new(None);
static LOGS: LazyLock<broadcast::Sender<LogMessage>> = LazyLock::new(|| broadcast::channel(256).0);

pub fn subscribe() -> broadcast::Receiver<LogMessage> {
    LOGS.subscribe()
}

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
        LOGS.clone(),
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
        self.tunnel
            .set_disallow_inbound_private(meow_config::effective_disallow_inbound_private(
                raw.disallow_inbound_private,
            ));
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
        drop(settings);
        drop(current);
        if change_web {
            crate::control::change_web(listener);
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
        live.clear_capture();
        live.tunnel.reconcile_health_checks(&[]);
        live.tunnel.statistics().close_all_connections();
        live.tunnel.close_all_udp_sessions();
    }
    meow_common::clear_host_resolver();
    UPLINK.lock().take();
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
}
