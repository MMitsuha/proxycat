//! UDP routing adapted from meow-rs 5ace539, meow-listener/src/{tun/udp,udp_route}.rs.
//! Copyright (c) 2026 Max Lv, MIT (see ../../LICENSE.meow-ios).
use super::{loops, metadata, Drops, NetworkPlan};
use anyhow::{ensure, Context, Result};
use futures::{
    future::{BoxFuture, Shared},
    stream::FuturesUnordered,
    FutureExt, StreamExt,
};
use meow_common::{AdapterType, Network};
use meow_dns::server::DnsServer;
use meow_proxy::group::{prime_udp_selection_shape, UdpSelectionLease};
use meow_tunnel::{
    udp::{UdpSession, DEFAULT_UDP_IDLE},
    PreHandleVerdict, Tunnel,
};
use std::{
    collections::HashMap,
    net::{Ipv4Addr, SocketAddr},
    sync::Arc,
    time::Duration,
};
use tokio::{
    sync::{mpsc, OwnedSemaphorePermit, Semaphore},
    task::JoinSet,
    time::{sleep, timeout},
};

pub(super) const MAX_FLOWS: usize = 96;
const MAX_QUERIES: usize = 32;
pub(super) const QUEUE: usize = 16;
pub(super) const QUEUED_BYTES: usize = 2 * 1024 * 1024;
type Key = (SocketAddr, SocketAddr);
type Datagram = (Vec<u8>, OwnedSemaphorePermit);

struct Entry {
    tx: mpsc::Sender<Datagram>,
    // A single kernel subscription per flow, also checked on admission so
    // the first post-change datagram cannot enter a retiring flow's queue.
    flush: Shared<BoxFuture<'static, ()>>,
}

#[derive(Clone)]
struct Replies {
    socket: Arc<lwip::UdpSendHalf>,
    drops: Arc<Drops>,
}

impl Replies {
    fn send(&self, (src, dst): Key, data: &[u8]) {
        if self.socket.send_to(data, &dst, &src).is_err() {
            self.drops.record();
        }
    }
}

pub(super) struct Flows {
    entries: HashMap<Key, Entry>,
    // Admission and UDP relays poll the shared flush future on the same
    // task. A concurrent poll would report Pending even during a flush.
    workers: FuturesUnordered<BoxFuture<'static, Key>>,
    queries: JoinSet<()>,
    bytes: Arc<Semaphore>,
    replies: Replies,
}

impl Flows {
    pub(super) fn new(socket: lwip::UdpSendHalf, drops: Arc<Drops>) -> Self {
        Self {
            entries: HashMap::new(),
            workers: FuturesUnordered::new(),
            queries: JoinSet::new(),
            bytes: Arc::new(Semaphore::new(QUEUED_BYTES)),
            replies: Replies {
                socket: Arc::new(socket),
                drops,
            },
        }
    }

    pub(super) fn receive(
        &mut self,
        tunnel: &Tunnel,
        plan: &NetworkPlan,
        (data, src, dst): lwip::UdpPkt,
    ) {
        let key = (src, dst);
        let Ok(charge) = self.bytes.clone().try_acquire_many_owned(data.len() as u32) else {
            self.replies.drops.record();
            return;
        };
        if plan.hijack(dst, false) {
            if self.queries.len() >= MAX_QUERIES {
                self.replies.drops.record();
                return;
            }
            let replies = self.replies.clone();
            let resolver = tunnel.resolver();
            let mut flush = tunnel.inner().udp_flush_watch();
            self.queries.spawn(async move {
                let _charge = charge;
                tokio::select! {
                    biased;
                    () = flush.flushed() => {}
                    result = timeout(Duration::from_secs(15), DnsServer::handle_query(&data, &resolver)) => {
                        if let Ok(Ok(answer)) = result {
                            replies.send(key, &answer);
                        }
                    }
                }
            });
            return;
        }
        if loops(plan, dst.ip()) {
            return;
        }
        if let Some(entry) = self.entries.get(&key) {
            if !entry.tx.is_closed() && entry.flush.clone().now_or_never().is_none() {
                if entry.tx.try_send((data, charge)).is_err() {
                    self.replies.drops.record();
                }
                return;
            }
        }
        // Count unreaped and closing tasks too, even for a reused tuple.
        if self.workers.len() >= MAX_FLOWS {
            self.replies.drops.record();
            return;
        }
        let mut watch = tunnel.inner().udp_flush_watch();
        let flush = tokio::task::unconstrained(async move { watch.flushed().await })
            .boxed()
            .shared();
        let (tx, rx) = mpsc::channel(QUEUE);
        let _ = tx.try_send((data, charge));
        self.entries.insert(
            key,
            Entry {
                tx,
                flush: flush.clone(),
            },
        );
        let tunnel = tunnel.clone();
        let replies = self.replies.clone();
        self.workers.push(
            async move {
                tokio::select! {
                    biased;
                    () = flush => {}
                    result = relay(tunnel, key, rx, replies) => {
                        if let Err(error) = result {
                            tracing::debug!(%error, "UDP relay ended");
                        }
                    }
                }
                key
            }
            .boxed(),
        );
    }

    pub(super) fn is_empty(&self) -> bool {
        self.workers.is_empty() && self.queries.is_empty()
    }

    pub(super) async fn reap(&mut self) {
        tokio::select! {
            _ = self.queries.join_next(), if !self.queries.is_empty() => {}
            Some(key) = self.workers.next(), if !self.workers.is_empty() => {
                // A same-tuple replacement may already own the entry.
                if self.entries.get(&key).is_some_and(|e| e.tx.is_closed()) {
                    self.entries.remove(&key);
                }
            }
        }
    }

    pub(super) async fn shutdown(&mut self) {
        self.entries.clear();
        self.workers.clear();
        self.queries.shutdown().await;
    }
}

struct Outbound(UdpSession);

impl Drop for Outbound {
    fn drop(&mut self) {
        let _ = self.0.conn.close();
    }
}

async fn dial(tunnel: &Tunnel, (src, dst): Key) -> Result<(Outbound, SocketAddr)> {
    let inner = tunnel.inner();
    let mut meta = metadata(Network::Udp, src, dst);
    ensure!(
        !matches!(inner.pre_handle_metadata(&mut meta), PreHandleVerdict::Drop),
        "Unmapped UDP destination"
    );
    let mut overridden = false;
    if meta.domain_udp_target().is_some() {
        if let Some(address) = inner
            .resolver()
            .resolve_hosts_override(&meta.host)
            .await
            .into_option()
        {
            meta.dst_ip = Some(address.context("Unresolved UDP hosts override")?);
            overridden = true;
        }
    }
    let target = inner
        .resolve_proxy_lazy(&mut meta)
        .await
        .context("No UDP route")?;
    let proxy = &target.adapter;
    let conn = if overridden {
        // Pin group picks by the original name before the terminal literal dial.
        let mut lease = UdpSelectionLease::default();
        lease
            .dial(async {
                prime_udp_selection_shape(proxy.as_ref(), &meta).await;
                inner.dial_udp_hosts_override(&target, &mut meta).await
            })
            .await?
    } else {
        inner
            .dial_udp_with_literal_retry_routed(
                proxy.as_ref(),
                &mut meta,
                &target.rule_name,
                &target.rule_payload,
            )
            .await?
    };
    let address = if proxy.adapter_type() == AdapterType::Dns {
        meta.dns_udp_dst(Some(dst))
    } else {
        SocketAddr::new(
            meta.dst_ip.unwrap_or(Ipv4Addr::UNSPECIFIED.into()),
            meta.dst_port,
        )
    };
    Ok((
        Outbound(UdpSession::new(conn, proxy.name().into())),
        address,
    ))
}

// ProxyPacketConn may report no source on a bound transport. A delegated
// hostname may also resolve to a different IP remotely. Where we do know
// the peer, avoid attributing a foreign datagram to the requested address.
// DIRECT can change its selected candidate, so ask again for each reply.
pub(super) fn reply_source(
    mut claimed: SocketAddr,
    requested: SocketAddr,
    sender: SocketAddr,
    local_peer: Option<SocketAddr>,
    delegated: bool,
) -> Option<SocketAddr> {
    let ip = sender.ip().to_canonical();
    if ip.is_unspecified() {
        return Some(claimed);
    }
    let peer = local_peer.or_else(|| (!delegated).then_some(requested));
    if let Some(peer) = peer {
        let expected = peer.ip().to_canonical();
        if !expected.is_unspecified() && expected != ip {
            return None;
        }
        // A server can answer from a second port (e.g. TFTP). Expose its
        // actual port instead of passing it off as the original service.
        if peer.port() != sender.port() {
            claimed.set_port(sender.port());
        }
    }
    Some(claimed)
}

async fn relay(
    tunnel: Tunnel,
    key: Key,
    mut rx: mpsc::Receiver<Datagram>,
    replies: Replies,
) -> Result<()> {
    let (outbound, address) = timeout(Duration::from_secs(30), dial(&tunnel, key)).await??;
    let session = &outbound.0;
    // Drive both entire loops concurrently. In particular, an upload must
    // never cancel a partial read on a stream-framed packet connection.
    let upload = async {
        while let Some((data, _charge)) = rx.recv().await {
            let written = session.conn.write_packet(&data, &address).await?;
            ensure!(written == data.len(), "Short UDP write");
            session.touch();
        }
        Ok(())
    };
    let download = async {
        let mut buf = vec![0; u16::MAX as usize];
        loop {
            let (n, sender) = session.conn.read_packet(&mut buf).await?;
            let Some(source) = reply_source(
                key.1,
                address,
                sender,
                session.conn.local_udp_destination(address),
                session.conn.udp_target_is_delegated(),
            ) else {
                continue;
            };
            replies.send((key.0, source), &buf[..n]);
            session.touch();
        }
    };
    let idle = async {
        while let Some(left) = DEFAULT_UDP_IDLE.checked_sub(session.idle_for()) {
            sleep(left).await;
        }
    };
    tokio::select! {
        result = upload => result,
        result = download => result,
        () = idle => Ok(()),
        () = session.conn.controller_closed() => Ok(()),
    }
}
