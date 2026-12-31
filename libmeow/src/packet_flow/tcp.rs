use super::{local, loops, metadata, NetworkPlan};
use meow_common::{
    sniffer::{http::inspect_http, tls::inspect_tls, SniffResult},
    Metadata, Network,
};
use meow_tunnel::Tunnel;
use std::{
    net::{Ipv4Addr, Ipv6Addr, SocketAddr},
    sync::Arc,
    time::Duration,
};
use tokio::{
    io::{copy_bidirectional, AsyncRead, AsyncReadExt},
    net::TcpStream,
    sync::Semaphore,
    time::timeout,
};

#[derive(Debug, PartialEq, Eq)]
pub(super) enum Route {
    Dns,
    Loopback(SocketAddr),
    Tunnel,
    Drop,
}

pub(super) fn route(plan: &NetworkPlan, src: SocketAddr, dst: SocketAddr) -> Route {
    if plan.hijack(dst, true) {
        Route::Dns
    } else if plan.loopback.contains(&dst.ip()) {
        if !local(src.ip()) {
            return Route::Drop;
        }
        let ip = if dst.is_ipv4() {
            Ipv4Addr::LOCALHOST.into()
        } else {
            Ipv6Addr::LOCALHOST.into()
        };
        Route::Loopback(SocketAddr::new(ip, dst.port()))
    } else if loops(plan, dst.ip()) {
        Route::Drop
    } else {
        Route::Tunnel
    }
}

pub(super) async fn relay(
    tunnel: Tunnel,
    mut stream: lwip::TcpStream,
    src: SocketAddr,
    dst: SocketAddr,
    route: Route,
    budget: Arc<Semaphore>,
) {
    match route {
        Route::Drop => {}
        Route::Dns => {
            let _ =
                meow_dns::server::serve_tcp_stream(stream, tunnel.resolver_slot(), budget).await;
        }
        Route::Loopback(address) => {
            if let Ok(Ok(mut socket)) =
                timeout(Duration::from_secs(5), TcpStream::connect(address)).await
            {
                let _ = copy_bidirectional(&mut stream, &mut socket).await;
            }
        }
        Route::Tunnel => {
            let inner = tunnel.inner();
            let mut meta = metadata(Network::Tcp, src, dst);
            inner.prefill_inbound_host(&mut meta);
            let Ok(mut prefix) = first_payload(&mut stream, &mut meta).await else {
                return;
            };
            inner
                .capture
                .scope(meow_tunnel::tcp::handle_tcp_stream(
                    inner,
                    &mut stream,
                    meta,
                    &mut prefix,
                ))
                .await;
        }
    }
}

fn inspect_many_headers(prefix: &[u8]) -> SniffResult {
    // A complete header needs at least "X:\n". Reserve one extra slot
    // for a partial line. The sniff window already limits prefix to 8 KiB.
    let mut headers = vec![httparse::EMPTY_HEADER; prefix.len() / 3 + 1];
    let mut request = httparse::Request::new(&mut headers);
    match request.parse(prefix) {
        Ok(httparse::Status::Complete(_)) => {}
        Ok(httparse::Status::Partial) => return SniffResult::NeedMore,
        Err(_) => return SniffResult::NoMatch,
    }

    // The kernel inspector also has 32 slots. Give it only the unique
    // Host field so its authority validation and normalization still apply.
    let mut hosts = request
        .headers
        .iter()
        .filter(|h| h.name.eq_ignore_ascii_case("host"));
    let (Some(host), None) = (hosts.next(), hosts.next()) else {
        return SniffResult::NoMatch;
    };
    let probe = [
        b"GET / HTTP/1.1\r\nHost: ".as_slice(),
        host.value,
        b"\r\n\r\n",
    ]
    .concat();
    inspect_http(&probe)
}

const HTTP_METHODS: &[&[u8]] = &[
    b"GET ",
    b"POST ",
    b"PUT ",
    b"DELETE ",
    b"HEAD ",
    b"OPTIONS ",
    b"PATCH ",
    b"CONNECT ",
    b"TRACE ",
];

fn is_http_method(method: &str) -> bool {
    matches!(
        method,
        "GET" | "POST" | "PUT" | "DELETE" | "HEAD" | "OPTIONS" | "PATCH" | "CONNECT" | "TRACE"
    )
}

// A reverse DNS hit is only a hint: two hosts can share an IP. Inspect
// client-first protocols on any port and replay exactly the consumed bytes.
// Use the kernel's parsers, including their split-record TLS handling.
pub(super) async fn first_payload(
    stream: &mut (impl AsyncRead + Unpin),
    meta: &mut Metadata,
) -> std::io::Result<Vec<u8>> {
    const LIMIT: usize = 8192;
    let mut prefix = Vec::new();
    let mut web = false;
    let gather = async {
        let mut buf = [0; 2048];
        while prefix.len() < LIMIT {
            let room = buf.len().min(LIMIT - prefix.len());
            let n = stream.read(&mut buf[..room]).await?;
            if n == 0 {
                break;
            }
            prefix.extend_from_slice(&buf[..n]);
            let result = if prefix[0] == 0x16 {
                web = true;
                inspect_tls(&prefix)
            } else {
                // The core inspector can return a name after just one Host
                // line. Wait for the entire header so a split duplicate or
                // missing terminator cannot lend the request that authority.
                let mut headers = [httparse::EMPTY_HEADER; 32];
                let mut request = httparse::Request::new(&mut headers);
                let parsed = request.parse(&prefix);
                let http_method = request.method.is_some_and(is_http_method);
                match parsed {
                    Ok(httparse::Status::Complete(_)) if http_method => {
                        web = true;
                        inspect_http(&prefix)
                    }
                    Err(httparse::Error::TooManyHeaders) if http_method => {
                        web = true;
                        inspect_many_headers(&prefix)
                    }
                    Ok(httparse::Status::Partial)
                        if http_method
                            || (request.method.is_none()
                                && HTTP_METHODS.iter().any(|m| m.starts_with(&prefix))) =>
                    {
                        web = true;
                        SniffResult::NeedMore
                    }
                    _ => {
                        web = false;
                        SniffResult::NoMatch
                    }
                }
            };
            match result {
                SniffResult::NeedMore => continue,
                SniffResult::Host(host) => return Ok(Some(host)),
                SniffResult::NoMatch => break,
            }
        }
        Ok::<_, std::io::Error>(None)
    };
    let name = timeout(Duration::from_millis(200), gather)
        .await
        .unwrap_or(Ok(None))?;
    if let Some(host) = name {
        // Align rule and dial names without replacing the real destination IP.
        meta.host = host.clone();
        meta.sniff_host = host;
    } else if prefix.is_empty() || web {
        // Ambiguous HTTP and unnamed TLS must never inherit a different
        // site's policy from reverse DNS. rule_host() prefers this literal.
        if let Some(ip) = meta.dst_ip {
            meta.sniff_host = ip.to_string().into();
        }
    }
    Ok(prefix)
}
