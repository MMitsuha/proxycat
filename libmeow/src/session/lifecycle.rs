use super::{
    apply_tunnel_globals, current, headroom, health, install_dns, install_tracing, Live,
    TunnelGlobals, LEVEL, LOGS, SESSION, UPLINK,
};
use crate::{profile, runtime};
use anyhow::{bail, ensure, Result};
use dashmap::DashMap;
use meow_api::{log_stream::LogMessage, ApiServer};
use meow_config::{
    proxy_provider_refresh::ProxyProviderRefreshSupervisor,
    rule_provider_refresh::RefreshSupervisor,
};
use meow_tunnel::{TrackedTcp, Tunnel};
use parking_lot::{Mutex, RwLock};
use serde_json::Value;
use std::{
    collections::HashMap,
    path::Path,
    sync::{
        atomic::{AtomicBool, Ordering},
        Arc,
    },
    time::Duration,
};
use tokio::sync::broadcast;
use tokio_util::sync::CancellationToken;

pub fn prepare(root: &Path, available: u64, https_grant: Option<&str>) -> Result<Value> {
    #[cfg(target_os = "macos")]
    ensure!(UPLINK.lock().is_some(), "No physical interface bound");
    prepare_session(root, available, https_grant)
}

pub(super) fn prepare_session(
    root: &Path,
    available: u64,
    https_grant: Option<&str>,
) -> Result<Value> {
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
    let globals = TunnelGlobals::resolve(&config.raw)?;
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
    apply_tunnel_globals(&tunnel, &config.raw, &globals);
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

    fn teardown_runtime(&self, clear_routing: bool) {
        self.active_modules.store(false, Ordering::Release);
        self.shutdown.cancel();
        let forwarder = self.log_forwarder.lock().take();
        if tokio::runtime::Handle::try_current().is_ok() {
            if let Some(task) = forwarder {
                task.abort();
            }
            self.rule_refresh
                .commit_registry(&self.rules, HashMap::new());
            self.proxies.clear();
            self.proxy_refresh.reconcile(&self.proxies, None);
        } else {
            runtime().block_on(async {
                self.rule_refresh
                    .commit_registry(&self.rules, HashMap::new());
                self.proxies.clear();
                self.proxy_refresh.reconcile(&self.proxies, None);
                if let Some(task) = forwarder {
                    task.abort();
                    let _ = task.await;
                }
            });
        }
        self.clear_capture();
        self.tunnel.reconcile_health_checks(&[]);
        if clear_routing {
            self.tunnel.reload_routing_with_https(
                HashMap::new(),
                Vec::new(),
                HashMap::new(),
                None,
                meow_proxy::dialer::ProxyRegistry::default(),
                None,
            );
            crate::packet_flow::revoke();
        }
        self.tunnel.statistics().close_all_connections();
        self.tunnel.close_all_udp_sessions();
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
        self.teardown_runtime(true);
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
        let globals = TunnelGlobals::resolve(&raw)?;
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
            apply_tunnel_globals(&self.tunnel, &raw, &globals);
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
        live.teardown_runtime(false);
    }
    meow_common::clear_host_resolver();
    UPLINK.lock().take();
}

#[cfg(test)]
pub(crate) fn prepare_session_for_test(root: &Path) -> Result<Value> {
    prepare_session(root, 0, None)
}
