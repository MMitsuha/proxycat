//! One process-wide lwIP owner. Swift lends a packet only for the duration
//! of ingest/write, and uses a generation number to reject late callbacks.
mod tcp;
mod udp;

use crate::{profile::NetworkPlan, runtime};
use anyhow::{ensure, Result};
use futures::{SinkExt, StreamExt};
use meow_common::{ConnType, Metadata, Network};
use meow_tunnel::Tunnel;
use parking_lot::{Mutex, RwLock};
use std::{
    net::{IpAddr, Ipv4Addr, Ipv6Addr, SocketAddr},
    sync::{
        atomic::{AtomicU64, Ordering},
        Arc,
    },
    time::Duration,
};
use tokio::{
    sync::{mpsc, watch, Semaphore},
    task::{JoinHandle, JoinSet},
};
use tokio_util::sync::CancellationToken;

const MTU: usize = 1500;
const INPUT_QUEUE: usize = 256;
const MAX_TCP: usize = 128;
const DRAIN_LIMIT: Duration = Duration::from_secs(3);
const V4: Ipv4Addr = Ipv4Addr::new(198, 18, 0, 1);
const V6: Ipv6Addr = Ipv6Addr::new(0xfd00, 0x7f, 0, 0, 0, 0, 0, 1);
type Write = extern "C" fn(u64, *const u8, usize);

// The ingress gate never waits for a join or calls back into the session.
static INPUT: RwLock<Option<Input>> = RwLock::new(None);
static OWNER: Mutex<Option<Owner>> = Mutex::new(None);
#[cfg(test)]
pub(crate) static TEST_SERIAL: Mutex<()> = Mutex::new(());

#[derive(Default)]
struct Drops(AtomicU64);

impl Drops {
    fn record(&self) {
        let total = self.0.fetch_add(1, Ordering::Relaxed).wrapping_add(1);
        if total.is_power_of_two() {
            tracing::warn!(total, "Packet flow dropped traffic at capacity");
        }
    }
}

struct Input {
    generation: u64,
    tx: mpsc::Sender<Vec<u8>>,
    drops: Arc<Drops>,
}

impl Input {
    fn submit(&self, generation: u64, packet: &[u8]) -> bool {
        if generation != self.generation || !valid_frame(packet) {
            return false;
        }
        let Ok(permit) = self.tx.try_reserve() else {
            self.drops.record();
            return false;
        };
        permit.send(packet.to_vec());
        true
    }
}

fn valid_frame(packet: &[u8]) -> bool {
    if packet.is_empty() || packet.len() > MTU {
        return false;
    }
    match packet[0] >> 4 {
        4 if packet.len() >= 20 => {
            let header = usize::from(packet[0] & 15) * 4;
            (20..=packet.len()).contains(&header)
                && usize::from(u16::from_be_bytes([packet[2], packet[3]])) == packet.len()
        }
        6 if packet.len() >= 40 => {
            usize::from(u16::from_be_bytes([packet[4], packet[5]])) + 40 == packet.len()
        }
        _ => false,
    }
}

struct Owner {
    stop: CancellationToken,
    worker: JoinHandle<()>,
    core_done: watch::Receiver<bool>,
}

impl Owner {
    fn drained(&self) -> bool {
        self.stop.is_cancelled() && self.worker.is_finished() && *self.core_done.borrow()
    }

    async fn drain(&mut self) {
        if !self.worker.is_finished() {
            let _ = (&mut self.worker).await;
        }
        // A closed watch without a positive acknowledgement isn't proof that
        // lwIP's global hooks have been cleared. Keep the owner in that case.
        let _ = self.core_done.wait_for(|done| *done).await;
    }
}

pub fn start(tunnel: Tunnel, plan: NetworkPlan, generation: u64, write: Write) -> Result<()> {
    let mut owner = OWNER.lock();
    ensure!(
        owner.as_ref().is_none_or(Owner::drained),
        "A packet stack is active or still stopping"
    );
    let _rt = runtime().enter();
    let (stack, tcp, udp) = lwip::NetStack::with_mtu(MTU as u16)?;
    let core_done = stack.core_done();
    let (tx, rx) = mpsc::channel(INPUT_QUEUE);
    let drops = Arc::new(Drops::default());
    let stop = CancellationToken::new();
    let pump = Pump {
        tunnel,
        plan,
        generation,
        write,
        drops: drops.clone(),
        stop: stop.clone(),
    };
    let worker = runtime().spawn(pump.run(stack, tcp, udp, rx));
    *owner = Some(Owner {
        stop,
        worker,
        core_done,
    });
    *INPUT.write() = Some(Input {
        generation,
        tx,
        drops,
    });
    Ok(())
}

pub fn ingest(generation: u64, bytes: &[u8]) -> bool {
    INPUT
        .read()
        .as_ref()
        .is_some_and(|input| input.submit(generation, bytes))
}

pub fn revoke() {
    INPUT.write().take();
}

pub fn stop() {
    let mut owner = OWNER.lock();
    let Some(active) = owner.as_mut() else { return };
    INPUT.write().take();
    active.stop.cancel();
    runtime().block_on(async {
        let _ = tokio::time::timeout(DRAIN_LIMIT, active.drain()).await;
    });
    if active.drained() {
        *owner = None;
    } else {
        tracing::error!("Packet stack teardown incomplete, blocking replacement");
    }
}

struct Pump {
    tunnel: Tunnel,
    plan: NetworkPlan,
    generation: u64,
    write: Write,
    drops: Arc<Drops>,
    stop: CancellationToken,
}

impl Pump {
    async fn run(
        self,
        stack: lwip::NetStack,
        mut tcp: lwip::TcpListener,
        udp: Box<lwip::UdpSocket>,
        mut rx: mpsc::Receiver<Vec<u8>>,
    ) {
        let (mut sink, mut output) = stack.split();
        let (reply, mut datagrams) = udp.split();
        let mut flows = udp::Flows::new(reply, self.drops.clone());
        let mut connections = JoinSet::new();
        let dns_budget = Arc::new(Semaphore::new(16));
        // Keep both stack halves alive until all users of lwIP handles have
        // exited. Ingress backpressure cannot stall egress or cancellation.
        {
            let input = async {
                while let Some(packet) = rx.recv().await {
                    if sink.send(packet).await.is_err() {
                        break;
                    }
                }
            };
            tokio::pin!(input);
            while !self.stop.is_cancelled() {
                tokio::select! {
                    () = self.stop.cancelled() => break,
                    () = &mut input => break,
                    frame = output.next() => {
                        let Some(Ok(bytes)) = frame else { break };
                        if !self.stop.is_cancelled() {
                            (self.write)(self.generation, bytes.as_ptr(), bytes.len());
                        }
                    }
                    accepted = tcp.next() => {
                        let Some((stream, src, dst)) = accepted else { break };
                        if connections.len() >= MAX_TCP {
                            self.drops.record();
                            continue;
                        }
                        let route = tcp::route(&self.plan, src, dst);
                        connections.spawn(tcp::relay(self.tunnel.clone(), stream, src, dst, route, dns_budget.clone()));
                    }
                    _ = connections.join_next(), if !connections.is_empty() => {}
                    packet = datagrams.next() => {
                        let Some(packet) = packet else { break };
                        flows.receive(&self.tunnel, &self.plan, packet);
                    }
                    () = flows.reap(), if !flows.is_empty() => {}
                }
            }
        }
        tokio::join!(connections.shutdown(), flows.shutdown());
    }
}

fn local(ip: IpAddr) -> bool {
    ip == V4 || ip == V6
}

// The connected subnet routes belong to the extension. Ordinary outbound
// dials into them could return to the tunnel. Explicit diversions run first.
fn loops(plan: &NetworkPlan, ip: IpAddr) -> bool {
    if plan.scoped {
        return local(ip);
    }
    match ip {
        IpAddr::V4(ip) => ip.octets()[..2] == V4.octets()[..2],
        IpAddr::V6(ip) => ip.octets()[..8] == V6.octets()[..8],
    }
}

fn metadata(network: Network, src: SocketAddr, dst: SocketAddr) -> Metadata {
    Metadata {
        network,
        conn_type: ConnType::Tun,
        src_ip: Some(src.ip()),
        src_port: src.port(),
        dst_ip: Some(dst.ip()),
        dst_port: dst.port(),
        in_name: "tun".into(),
        local_origin: local(src.ip()),
        ..Default::default()
    }
}

#[cfg(test)]
mod tests;
