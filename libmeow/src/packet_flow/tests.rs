//! Synthetic tunnel peer, following meow-lwip/rust/core_tests.rs
//! (Copyright (c) 2026 Max Lv, MIT, see ../../LICENSE.meow-ios).
//! The pinned stack disables ingress checksum verification. No TUN, system
//! DNS or physical interface is used. Echo sockets bind only to localhost.
use super::*;
use crate::profile::{parse, Settings};
use std::{
    net::UdpSocket,
    sync::mpsc::{sync_channel, Receiver, SyncSender},
    time::Instant,
};
use tokio::{
    io::{AsyncReadExt, AsyncWriteExt},
    net::TcpListener,
};

const WAIT: Duration = Duration::from_secs(3);
const SPORT: u16 = 48123;
const QUERY: &[u8] =
    b"\x01\x02\x01\x00\x00\x01\x00\x00\x00\x00\x00\x00\x04echo\x04test\x00\x00\x01\x00\x01";
const ANSWER: [u8; 4] = [192, 0, 2, 99];

fn fixture(rules: &str) -> (Tunnel, NetworkPlan) {
    let yaml = format!("dns: {{nameserver: ['127.0.0.1:65534']}}\nrules: [{rules}]");
    let (raw, plan) = parse(&yaml, &Settings::default(), true).unwrap();
    let cfg = meow_config::rebuild_from_raw(&raw).unwrap();
    let dns = runtime()
        .block_on(meow_config::parse_dns_from_raw(
            &raw,
            None,
            &cfg.proxies,
            None,
            None,
            None,
            None,
        ))
        .unwrap();
    assert_eq!(dns.resolver.mode(), meow_common::DnsMode::Mapping);
    dns.resolver.preload_cache(
        "echo.test",
        &[IpAddr::from(ANSWER)],
        Duration::from_secs(60),
    );
    let tunnel = Tunnel::new(dns.resolver);
    tunnel.update_routing(cfg.proxies, cfg.rules, cfg.sub_rules, cfg.dialer_registry);
    (tunnel, plan)
}

fn frame(dst: SocketAddr, protocol: u8, body: &[u8]) -> Vec<u8> {
    let mut bytes = match dst.ip() {
        IpAddr::V4(ip) => {
            let mut header = vec![0x45, 0];
            header.extend_from_slice(&((20 + body.len()) as u16).to_be_bytes());
            header.extend_from_slice(&[0, 0, 0, 0, 64, protocol, 0, 0]);
            header.extend_from_slice(&V4.octets());
            header.extend_from_slice(&ip.octets());
            header
        }
        IpAddr::V6(ip) => {
            let mut header = vec![0x60, 0, 0, 0];
            header.extend_from_slice(&(body.len() as u16).to_be_bytes());
            header.extend_from_slice(&[protocol, 64]);
            header.extend_from_slice(&V6.octets());
            header.extend_from_slice(&ip.octets());
            header
        }
    };
    bytes.extend_from_slice(body);
    bytes
}

fn datagram(dst: SocketAddr, data: &[u8]) -> Vec<u8> {
    let mut body = SPORT.to_be_bytes().to_vec();
    body.extend_from_slice(&dst.port().to_be_bytes());
    body.extend_from_slice(&((8 + data.len()) as u16).to_be_bytes());
    body.extend_from_slice(&[0, 0]);
    body.extend_from_slice(data);
    frame(dst, 17, &body)
}

fn segment(dst: SocketAddr, seq: u32, ack: u32, flags: u8, data: &[u8]) -> Vec<u8> {
    let mut body = SPORT.to_be_bytes().to_vec();
    body.extend_from_slice(&dst.port().to_be_bytes());
    body.extend_from_slice(&seq.to_be_bytes());
    body.extend_from_slice(&ack.to_be_bytes());
    body.extend_from_slice(&[0x50, flags, 255, 255, 0, 0, 0, 0]);
    body.extend_from_slice(data);
    frame(dst, 6, &body)
}

type Output = (u64, Vec<u8>);
static OUTPUT: Mutex<Option<SyncSender<Output>>> = Mutex::new(None);

extern "C" fn write(generation: u64, bytes: *const u8, length: usize) {
    if let Some(tx) = OUTPUT.lock().as_ref() {
        // SAFETY: the pump keeps this frame alive until the callback returns.
        let frame = unsafe { std::slice::from_raw_parts(bytes, length) };
        let _ = tx.try_send((generation, frame.to_vec()));
    }
}

struct Peer {
    generation: u64,
    output: Receiver<Output>,
    _lock: parking_lot::MutexGuard<'static, ()>,
}

impl Peer {
    fn new(tunnel: &Tunnel, plan: &NetworkPlan) -> Self {
        let lock = TEST_SERIAL.lock();
        let (tx, output) = sync_channel(64);
        *OUTPUT.lock() = Some(tx);
        start(tunnel.clone(), plan.clone(), 1, write).unwrap();
        Self {
            generation: 1,
            output,
            _lock: lock,
        }
    }

    fn send(&self, packet: &[u8]) {
        assert!(ingest(self.generation, packet));
    }

    fn reply(&self, dst: SocketAddr, protocol: u8, accept: impl Fn(&[u8]) -> bool) -> Vec<u8> {
        let deadline = Instant::now() + WAIT;
        loop {
            let (generation, frame) = self
                .output
                .recv_timeout(deadline.saturating_duration_since(Instant::now()))
                .unwrap();
            assert_eq!(self.generation, generation);
            assert!(valid_frame(&frame));
            let body = match dst.ip() {
                IpAddr::V4(ip) => {
                    assert_eq!(frame[9], protocol);
                    assert_eq!(frame[12..16], ip.octets());
                    assert_eq!(frame[16..20], V4.octets());
                    &frame[20..]
                }
                IpAddr::V6(ip) => {
                    assert_eq!(frame[6], protocol);
                    assert_eq!(frame[8..24], ip.octets());
                    assert_eq!(frame[24..40], V6.octets());
                    &frame[40..]
                }
            };
            assert_eq!(body[0..2], dst.port().to_be_bytes());
            assert_eq!(body[2..4], SPORT.to_be_bytes());
            if accept(body) {
                return body.to_vec();
            }
        }
    }

    fn tcp_send(&self, dst: SocketAddr, data: &[u8]) {
        self.send(&segment(dst, 1000, 0, 0x02, &[]));
        let syn = self.reply(dst, 6, |s| s[13] & 0x12 == 0x12);
        let ack = u32::from_be_bytes(syn[4..8].try_into().unwrap()).wrapping_add(1);
        self.send(&segment(dst, 1001, ack, 0x10, &[]));
        self.send(&segment(dst, 1001, ack, 0x18, data));
    }

    fn tcp_reply(&self, dst: SocketAddr) -> Vec<u8> {
        let header = |body: &[u8]| usize::from(body[12] >> 4) * 4;
        let reply = self.reply(dst, 6, |body| body.len() > header(body));
        reply[header(&reply)..].to_vec()
    }
}

impl Drop for Peer {
    fn drop(&mut self) {
        stop();
        OUTPUT.lock().take();
    }
}

#[test]
fn bounded_ingress_rejects_invalid_packets_before_copy() {
    let (tx, mut rx) = mpsc::channel(1);
    let input = Input {
        tx,
        generation: 2,
        drops: Arc::default(),
    };
    let mut packet = datagram(([192, 0, 2, 10], 1234).into(), b"x");
    assert!(!input.submit(1, &packet));
    assert!(!input.submit(2, &packet[..19]));
    assert!(!input.submit(2, &packet[..28]));
    assert!(!input.submit(2, &[0x60; 40]));
    assert!(!input.submit(2, &[0x45; MTU + 1]));
    assert!(input.submit(2, &packet));
    assert!(!input.submit(2, &packet));
    assert_eq!(input.drops.0.load(Ordering::Relaxed), 1);
    packet.fill(0);
    assert_eq!(rx.try_recv().unwrap().last(), Some(&b'x'));
}

#[test]
fn restart_rejects_stale_ingress_and_runs_both_dns_families() {
    let (tunnel, plan) = fixture("'MATCH,REJECT'");
    let mut peer = Peer::new(&tunnel, &plan);
    for dst in ["198.18.0.2:53", "[fd00:7f::2]:53", "198.18.0.2:53"] {
        let dst = dst.parse().unwrap();
        let packet = datagram(dst, QUERY);
        assert!(start(tunnel.clone(), plan.clone(), peer.generation + 1, write).is_err());
        assert!(!ingest(peer.generation - 1, &packet));
        peer.send(&packet);
        let output = peer.reply(dst, 17, |_| true);
        assert_eq!(output[8..10], QUERY[..2]);
        assert_ne!(output[10] & 0x80, 0);
        assert!(output.ends_with(&ANSWER));
        stop();
        stop();
        assert!(!ingest(peer.generation, &packet));
        assert!(OWNER.lock().is_none());
        peer.generation += 1;
        start(tunnel.clone(), plan.clone(), peer.generation, write).unwrap();
    }
}

#[test]
fn tcp_dns_uses_length_framing_and_the_same_resolver() {
    let (tunnel, plan) = fixture("'MATCH,REJECT'");
    let peer = Peer::new(&tunnel, &plan);
    let dst = "198.18.0.2:53".parse().unwrap();
    let mut request = (QUERY.len() as u16).to_be_bytes().to_vec();
    request.extend_from_slice(QUERY);
    peer.tcp_send(dst, &request);
    let answer = peer.tcp_reply(dst);
    assert_eq!(
        usize::from(u16::from_be_bytes([answer[0], answer[1]])),
        answer.len() - 2
    );
    assert_eq!(answer[2..4], QUERY[..2]);
    assert!(answer.ends_with(&ANSWER));
}

#[test]
fn udp_replies_keep_original_tuple_and_flush_reopens_flow() {
    let socket = UdpSocket::bind("127.0.0.1:0").unwrap();
    socket.set_read_timeout(Some(WAIT)).unwrap();
    let dst = socket.local_addr().unwrap();
    let (tunnel, plan) = fixture("'MATCH,DIRECT'");
    let peer = Peer::new(&tunnel, &plan);
    let mut ids = vec![];
    for message in [b"one", b"two"] {
        peer.send(&datagram(dst, message));
        let mut buf = [0; 16];
        let (len, addr) = socket.recv_from(&mut buf).unwrap();
        assert_eq!(&buf[..len], message);
        for response in [b"reply", b"extra"] {
            socket.send_to(response, addr).unwrap();
            assert_eq!(&peer.reply(dst, 17, |_| true)[8..], response);
        }
        // DIRECT permits a server to reply from a different port. The client
        // must see that port rather than having it attributed to the first.
        let alternate = UdpSocket::bind("127.0.0.1:0").unwrap();
        alternate.send_to(b"other", addr).unwrap();
        let output = peer.reply(alternate.local_addr().unwrap(), 17, |_| true);
        assert_eq!(&output[8..], b"other");
        let info = tunnel
            .statistics()
            .active_connections()
            .into_iter()
            .find(|c| !ids.contains(&c.id))
            .unwrap();
        assert_eq!(info.metadata.src_ip, Some(V4.into()));
        assert_eq!(info.metadata.src_port, SPORT);
        assert_eq!(info.metadata.dst_ip, Some(dst.ip()));
        assert_eq!(info.metadata.dst_port, dst.port());
        assert_eq!(info.metadata.conn_type, ConnType::Tun);
        ids.push(info.id);
        assert_eq!(tunnel.close_all_udp_sessions(), 1);
    }
    stop();
    assert_eq!(tunnel.statistics().active_connection_count(), 0);
    assert_eq!(tunnel.close_all_udp_sessions(), 0);
}

fn echo(peer: &Peer, listener: TcpListener, dst: SocketAddr, request: &[u8]) {
    peer.tcp_send(dst, request);
    let _socket = runtime().block_on(async {
        tokio::time::timeout(WAIT, async {
            let (mut socket, addr) = listener.accept().await.unwrap();
            assert!(addr.ip().is_loopback());
            let mut buf = vec![0; request.len()];
            socket.read_exact(&mut buf).await.unwrap();
            assert_eq!(buf, request);
            socket.write_all(b"pong").await.unwrap();
            socket
        })
        .await
        .unwrap()
    });
    assert_eq!(peer.tcp_reply(dst), b"pong");
}

#[test]
fn scoped_loopback_dials_only_the_configured_alias() {
    let (tunnel, _) = fixture("'MATCH,REJECT'");
    let (_, plan) = parse(
        "proxycat-ios-route-mode: profile\ntun: {route-address: ['10.7.0.1/32'], loopback-address: [10.7.0.1]}\nrules: ['MATCH,REJECT']",
        &Settings::default(), true,
    ).unwrap();
    let listener = runtime()
        .block_on(TcpListener::bind("127.0.0.1:0"))
        .unwrap();
    let dst = SocketAddr::new(plan.loopback[0], listener.local_addr().unwrap().port());
    let other = "10.7.0.2:53".parse().unwrap();
    let src = SocketAddr::new(V4.into(), SPORT);
    assert_eq!(tcp::route(&plan, src, other), tcp::Route::Tunnel);
    assert_eq!(tcp::route(&plan, other, dst), tcp::Route::Drop);
    assert_eq!(
        tcp::route(&plan, src, dst),
        tcp::Route::Loopback(listener.local_addr().unwrap())
    );
    let peer = Peer::new(&tunnel, &plan);
    echo(&peer, listener, dst, b"ping");
}

#[test]
fn kernel_tcp_replays_http_prefix_and_matches_host_and_port() {
    let listener = runtime()
        .block_on(TcpListener::bind("127.0.0.1:0"))
        .unwrap();
    let dst = listener.local_addr().unwrap();
    let (tunnel, plan) = fixture(&format!(
        "'AND,((DOMAIN,alpha.test),(DST-PORT,{})),DIRECT','MATCH,REJECT'",
        dst.port()
    ));
    tunnel
        .resolver()
        .preload_cache("other.test", &[dst.ip()], Duration::from_secs(60));
    let peer = Peer::new(&tunnel, &plan);
    echo(
        &peer,
        listener,
        dst,
        b"GET / HTTP/1.1\r\nHost: alpha.test\r\n\r\n",
    );
}

#[test]
fn http_rule_uses_final_host_after_more_than_32_headers() {
    let (tunnel, _) = fixture("'DOMAIN,echo.test,DIRECT','MATCH,REJECT'");
    runtime().block_on(async {
        let mut meta = metadata(
            Network::Tcp,
            SocketAddr::new(V4.into(), SPORT),
            (ANSWER, 8080).into(),
        );
        let inner = tunnel.inner();
        inner.prefill_inbound_host(&mut meta);
        assert_eq!(meta.rule_host(), "echo.test");

        let request = format!(
            "GET / HTTP/1.1\r\n{}Host: Echo.Test:8080\r\n\r\n",
            "X: a\r\n".repeat(33)
        );
        let mut stream = request.as_bytes();
        let prefix = tcp::first_payload(&mut stream, &mut meta).await.unwrap();
        assert_eq!(prefix, request.as_bytes());
        assert!(matches!(
            inner.pre_handle_metadata(&mut meta),
            meow_tunnel::PreHandleVerdict::Continue
        ));
        let target = inner.resolve_proxy_lazy(&mut meta).await.unwrap();
        assert_eq!(target.adapter.name(), "DIRECT");
        assert_eq!(meta.sniff_host, "echo.test");
    });
}

fn hello(name: Option<&[u8]>) -> Vec<u8> {
    let mut body = vec![3, 3];
    body.extend_from_slice(&[0; 32]);
    body.extend_from_slice(&[0, 0, 2, 0x13, 1, 1, 0]);
    if let Some(name) = name {
        let n = name.len() as u8;
        body.extend_from_slice(&[0, n + 9, 0, 0, 0, n + 5, 0, n + 3, 0, 0, n]);
        body.extend_from_slice(name);
    } else {
        body.extend_from_slice(&[0, 0]);
    }
    let n = body.len() as u8;
    let mut record = vec![0x16, 3, 1, 0, n + 4, 1, 0, 0, n];
    record.extend_from_slice(&body);
    record
}

#[test]
fn tls_service_name_overrides_shared_ip_and_unnamed_hello_cannot_match_it() {
    let (tunnel, _) = fixture("'AND,((DOMAIN,echo.test),(DST-PORT,443)),DIRECT','MATCH,REJECT'");
    runtime().block_on(async {
        for (name, port, expected) in [
            (Some(b"echo.test".as_slice()), 443, "DIRECT"),
            (Some(b"beta.test".as_slice()), 443, "REJECT"),
            (Some(b"echo.test".as_slice()), 8443, "REJECT"),
            (None, 443, "REJECT"),
        ] {
            let dst = SocketAddr::from((ANSWER, port));
            let mut meta = metadata(Network::Tcp, SocketAddr::new(V4.into(), SPORT), dst);
            let inner = tunnel.inner();
            inner.prefill_inbound_host(&mut meta);
            assert_eq!(meta.rule_host(), "echo.test");
            let bytes = hello(name);
            let (mut client, mut stream) = tokio::io::duplex(8);
            let (sent, got) = tokio::join!(
                client.write_all(&bytes),
                tcp::first_payload(&mut stream, &mut meta),
            );
            sent.unwrap();
            assert_eq!(got.unwrap(), bytes);
            assert!(matches!(
                inner.pre_handle_metadata(&mut meta),
                meow_tunnel::PreHandleVerdict::Continue
            ));
            if name.is_none() {
                assert_eq!(meta.rule_host(), dst.ip().to_string());
            }
            let target = inner.resolve_proxy_lazy(&mut meta).await.unwrap();
            assert_eq!(target.adapter.name(), expected);
            assert_eq!(meta.dst_ip, Some(dst.ip()));
            assert_eq!(meta.dst_port, port);
        }
    });
}

#[test]
fn timed_out_teardown_requires_both_writer_and_core_acknowledgements() {
    let (done, core_done) = watch::channel(false);
    let stop = CancellationToken::new();
    let finish = CancellationToken::new();
    let worker = runtime().spawn(finish.clone().cancelled_owned());
    let mut owner = Owner {
        stop,
        worker,
        core_done,
    };
    owner.stop.cancel();
    runtime().block_on(async {
        assert!(
            tokio::time::timeout(Duration::from_millis(5), owner.drain())
                .await
                .is_err()
        );
        assert!(!owner.drained());
        finish.cancel();
        assert!(
            tokio::time::timeout(Duration::from_millis(5), owner.drain())
                .await
                .is_err()
        );
        assert!(!owner.drained());
        done.send(true).unwrap();
        tokio::time::timeout(WAIT, owner.drain()).await.unwrap();
        assert!(owner.drained());
    });
}

#[test]
fn udp_limits_and_flush_apply_before_any_outbound_is_polled() {
    let (tunnel, plan) = fixture("'MATCH,REJECT'");
    let _lock = TEST_SERIAL.lock();
    runtime().block_on(async {
        let (stack, listener, socket) = lwip::NetStack::with_mtu(MTU as u16).unwrap();
        let mut done = stack.core_done();
        let (send, recv) = socket.split();
        let drops = Arc::new(Drops::default());
        let mut flows = udp::Flows::new(send, drops.clone());
        let src = SocketAddr::new(V4.into(), SPORT);
        let dst = |i| SocketAddr::new(Ipv4Addr::LOCALHOST.into(), 49152 + i as u16);
        for _ in 0..=udp::QUEUE {
            flows.receive(&tunnel, &plan, (vec![1], src, dst(0)));
        }
        assert_eq!(drops.0.load(Ordering::Relaxed), 1, "per-flow queue");
        for i in 1..=udp::MAX_FLOWS {
            flows.receive(&tunnel, &plan, (vec![2], src, dst(i)));
        }
        assert_eq!(drops.0.load(Ordering::Relaxed), 2, "flow count");
        assert_eq!(tunnel.close_all_udp_sessions(), udp::MAX_FLOWS);
        tokio::time::timeout(WAIT, async {
            while !flows.is_empty() {
                flows.reap().await;
            }
        })
        .await
        .unwrap();
        let payload = vec![0; 32 * 1024];
        for i in 0..=udp::QUEUED_BYTES / payload.len() {
            flows.receive(&tunnel, &plan, (payload.clone(), src, dst(i)));
        }
        assert_eq!(
            drops.0.load(Ordering::Relaxed),
            3,
            "reassembled byte budget"
        );
        flows.shutdown().await;
        assert_eq!(tunnel.close_all_udp_sessions(), 0);
        drop((flows, listener, recv, stack));
        let _ = tokio::time::timeout(WAIT, done.wait_for(|ready| *ready))
            .await
            .unwrap()
            .unwrap();
    });
}

#[test]
fn hostless_and_partial_http_cannot_reuse_a_cached_policy() {
    let (tunnel, _) = fixture("'DOMAIN,echo.test,DIRECT','MATCH,REJECT'");
    runtime().block_on(async {
        for (request, late) in [
            (&b"GET / HTTP/1.0\r\n\r\n"[..], false),
            (
                b"GET / HTTP/1.1\r\nHost: alpha.test\r\nHost: echo.test\r\n\r\n",
                false,
            ),
            (b"GET / HTTP/1.1\r\nHo", true),
            (b"GET / HTTP/1.1\r\nHost: echo.test\r\n", true),
        ] {
            let dst = SocketAddr::from((ANSWER, 8080));
            let mut meta = metadata(Network::Tcp, SocketAddr::new(V4.into(), SPORT), dst);
            let inner = tunnel.inner();
            inner.prefill_inbound_host(&mut meta);
            assert_eq!(meta.rule_host(), "echo.test");
            let (mut client, mut stream) = tokio::io::duplex(256);
            client.write_all(request).await.unwrap();
            if !late {
                client.shutdown().await.unwrap();
            }
            let prefix = tokio::time::timeout(WAIT, tcp::first_payload(&mut stream, &mut meta))
                .await
                .unwrap()
                .unwrap();
            assert_eq!(prefix, request);
            if late {
                client.write_all(b"st: beta.test\r\n\r\n").await.unwrap();
            }
            assert!(matches!(
                inner.pre_handle_metadata(&mut meta),
                meow_tunnel::PreHandleVerdict::Continue
            ));
            assert_eq!(meta.rule_host(), dst.ip().to_string());
            let target = inner.resolve_proxy_lazy(&mut meta).await.unwrap();
            assert_eq!(target.adapter.name(), "REJECT");
        }
        // An unrelated binary protocol can still use its DNS mapping.
        let mut meta = metadata(
            Network::Tcp,
            SocketAddr::new(V4.into(), SPORT),
            (ANSWER, 2222).into(),
        );
        tunnel.inner().prefill_inbound_host(&mut meta);
        let mut binary = &b"\x00\x02\x01"[..];
        tcp::first_payload(&mut binary, &mut meta).await.unwrap();
        assert_eq!(meta.rule_host(), "echo.test");
    });
}

#[test]
fn udp_reply_attribution_respects_local_and_delegated_peers() {
    let requested = SocketAddr::from((ANSWER, 1234));
    let peer = SocketAddr::from(([192, 0, 2, 10], 1234));
    let unknown = SocketAddr::from(([0, 0, 0, 0], 0));
    let alt = SocketAddr::from(([192, 0, 2, 10], 9876));
    let source =
        |from, local, delegated| udp::reply_source(requested, requested, from, local, delegated);
    assert_eq!(source(peer, None, false), None);
    assert_eq!(source(peer, Some(peer), false), Some(requested));
    assert_eq!(source(requested, Some(peer), false), None);
    assert_eq!(source(unknown, Some(peer), false), Some(requested));
    assert_eq!(source(peer, None, true), Some(requested));
    assert_eq!(source(requested, Some(peer), true), None);
    assert_eq!(source(alt, Some(peer), false), Some((ANSWER, 9876).into()));
}

#[test]
fn revoke_stops_ingress_and_allows_clean_stop_and_restart() {
    let (tunnel, plan) = fixture("'MATCH,REJECT'");
    let mut peer = Peer::new(&tunnel, &plan);
    let dst: SocketAddr = "198.18.0.2:53".parse().unwrap();
    let packet = datagram(dst, QUERY);
    revoke();
    assert!(!ingest(peer.generation, &packet));
    stop();
    assert!(OWNER.lock().is_none());
    peer.generation += 1;
    start(tunnel.clone(), plan.clone(), peer.generation, write).unwrap();
    peer.send(&packet);
    let output = peer.reply(dst, 17, |_| true);
    assert!(output.ends_with(&ANSWER));
}

#[test]
fn non_http_text_protocols_preserve_reverse_dns_matching() {
    let (tunnel, _) = fixture("'DOMAIN,echo.test,DIRECT','MATCH,REJECT'");
    runtime().block_on(async {
        for payload in [
            b"PING\r\n".as_slice(),
            b"AUTH secret\r\n",
            b"GET mykey\r\n",
            b"*1\r\n$4\r\nPING\r\n",
            b"get mykey\r\n",
            b"stats\r\n",
            b"NICK alice\r\nUSER alice 0 * :Alice\r\n",
            b"NICK alice",
            b"EHLO client.example\r\n",
            b"a001 LOGIN user pass\r\n",
            b"USER alice\r\n",
            b"FOO / HTTP/1.1\r\n\r\n",
        ] {
            let dst = SocketAddr::from((ANSWER, 6379));
            let mut meta = metadata(Network::Tcp, SocketAddr::new(V4.into(), SPORT), dst);
            let inner = tunnel.inner();
            inner.prefill_inbound_host(&mut meta);
            assert_eq!(meta.rule_host(), "echo.test");
            let mut stream = payload;
            let prefix = tcp::first_payload(&mut stream, &mut meta).await.unwrap();
            assert_eq!(prefix, payload);
            assert_eq!(
                meta.rule_host(),
                "echo.test",
                "payload={:?}",
                String::from_utf8_lossy(payload)
            );
            let target = inner.resolve_proxy_lazy(&mut meta).await.unwrap();
            assert_eq!(target.adapter.name(), "DIRECT");
        }

        // Split non-HTTP command starting with an HTTP method name ("GET mykey" + "\r\n").
        let dst = SocketAddr::from((ANSWER, 11211));
        let mut meta = metadata(Network::Tcp, SocketAddr::new(V4.into(), SPORT), dst);
        tunnel.inner().prefill_inbound_host(&mut meta);
        let (mut client, mut stream) = tokio::io::duplex(64);
        let writer = async {
            client.write_all(b"GET mykey").await.unwrap();
            tokio::time::sleep(Duration::from_millis(10)).await;
            client.write_all(b"\r\n").await.unwrap();
            client.shutdown().await.unwrap();
        };
        let (_, prefix) = tokio::join!(writer, tcp::first_payload(&mut stream, &mut meta));
        assert_eq!(prefix.unwrap(), b"GET mykey\r\n");
        assert_eq!(meta.rule_host(), "echo.test");

        // Actual HTTP methods without a Host header still clear reverse DNS.
        for method in [
            "GET", "POST", "PUT", "DELETE", "HEAD", "OPTIONS", "PATCH", "CONNECT", "TRACE",
        ] {
            let req = format!("{method} / HTTP/1.1\r\n\r\n");
            let dst = SocketAddr::from((ANSWER, 80));
            let mut meta = metadata(Network::Tcp, SocketAddr::new(V4.into(), SPORT), dst);
            tunnel.inner().prefill_inbound_host(&mut meta);
            let mut stream = req.as_bytes();
            tcp::first_payload(&mut stream, &mut meta).await.unwrap();
            assert_eq!(meta.rule_host(), dst.ip().to_string(), "{method}");
        }
    });
}
