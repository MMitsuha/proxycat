//! Native commands run over an app-group Unix socket. The private router and
//! its per-session bearer token never depend on the optional Web listener.
use crate::{
    runtime,
    session::{self, Live},
};
use anyhow::{bail, ensure, Context, Result};
use axum::{
    body::{to_bytes, Body},
    http::{Request, StatusCode, Uri},
    response::IntoResponse,
};
use base64::{engine::general_purpose::STANDARD, Engine as _};
use hyper_util::{rt::TokioIo, service::TowerToHyperService};
use parking_lot::Mutex;
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::{
    collections::{HashMap, HashSet, VecDeque},
    future::Future,
    os::unix::fs::{FileTypeExt, PermissionsExt},
    path::Path,
    pin::Pin,
    sync::{
        atomic::{AtomicU64, Ordering},
        Arc,
    },
    task::{Context as TaskContext, Poll},
    time::Duration,
};
use tokio::{
    io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt, ReadBuf},
    net::{TcpListener, TcpStream, UnixListener, UnixStream},
    sync::{broadcast::error::RecvError, mpsc},
    task::{JoinHandle, JoinSet},
    time::timeout,
};
use tokio_util::sync::{CancellationToken, WaitForCancellationFutureOwned};
use tower::ServiceExt;

const INPUT_LIMIT: usize = 128 * 1024;
const OUTPUT_LIMIT: usize = 32 * 1024 * 1024;
const LOG_LIMIT: usize = 256;
static RESIDENT: AtomicU64 = AtomicU64::new(0);
static AVAILABLE: AtomicU64 = AtomicU64::new(0);

#[derive(Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
struct Command {
    method: String,
    path: String,
    #[serde(default)]
    body: String,
    #[serde(default = "timeout_default")]
    timeout_ms: u64,
}
fn timeout_default() -> u64 {
    5000
}
impl Command {
    fn deadline(&self) -> Duration {
        Duration::from_millis(self.timeout_ms.clamp(100, 120_000))
    }
}
struct Reply(u16, Vec<u8>);
impl Reply {
    fn json(data: Value) -> Result<Self> {
        Ok(Self(200, serde_json::to_vec(&data)?))
    }
    fn text(status: u16, data: &str) -> Self {
        Self(status, data.as_bytes().to_vec())
    }
}

#[derive(Default)]
struct History {
    seq: u64,
    messages: VecDeque<(u64, Value)>,
}
impl History {
    fn append(&mut self, event: meow_api::log_stream::LogMessage) {
        let level = event.level as u8;
        if level < session::LEVEL.load(Ordering::Acquire) {
            return;
        }
        self.seq = self.seq.wrapping_add(1);
        let mut msg = event.payload;
        if msg.len() > 4096 {
            msg.truncate(msg.floor_char_boundary(4096));
        }
        if self.messages.len() >= LOG_LIMIT {
            self.messages.pop_front();
        }
        self.messages.push_back((self.seq,json!({"id":self.seq,"time":event.time.unix_timestamp_nanos() as i64,"level":level,"message":msg})));
    }
}

#[derive(Clone, Copy, Default)]
struct TrafficSample {
    up: meow_common::atomic::Int,
    down: meow_common::atomic::Int,
    up_total: meow_common::atomic::Int,
    down_total: meow_common::atomic::Int,
}

struct Endpoint {
    live: Arc<Live>,
    history: Mutex<History>,
    traffic: Mutex<TrafficSample>,
    epoch: String,
    sample: AtomicU64,
}

impl Endpoint {
    fn sample_traffic(&self) {
        let (up_total, down_total) = self.live.tunnel.statistics().snapshot();
        let mut traffic = self.traffic.lock();
        traffic.up = up_total.saturating_sub(traffic.up_total);
        traffic.down = down_total.saturating_sub(traffic.down_total);
        traffic.up_total = up_total;
        traffic.down_total = down_total;
    }

    fn status(&self, since: Option<u64>, detail: bool) -> Value {
        let stats = self.live.tunnel.statistics();
        let snap = *self.traffic.lock();
        // An extension shutdown can occur between rate ticks. The detailed
        // recorder must see all bytes, including that final partial second.
        let (up_total, down_total) = if detail {
            stats.snapshot()
        } else {
            (snap.up_total, snap.down_total)
        };
        let (cursor, logs) = {
            let h = self.history.lock();
            (
                h.seq,
                h.messages
                    .iter()
                    .filter(|(id, _)| since.is_some_and(|cursor| *id > cursor))
                    .map(|(_, m)| m.clone())
                    .collect::<Vec<_>>(),
            )
        };
        let mut result = json!({
            "epoch": self.epoch, "up": snap.up, "down": snap.down,
            "upTotal": up_total, "downTotal": down_total,
            "connections": stats.active_connection_count(),
            "resident": RESIDENT.load(Ordering::Relaxed),
            "available": AVAILABLE.load(Ordering::Relaxed),
            "cursor": cursor, "logs": logs,
        });
        if detail {
            result["profileID"] = json!(self.live.settings.read().active_id);
            let table = self.live.tunnel.route_snapshot();
            let mut connections = stats.active_connections();
            if connections.len() > 1024 {
                // Keep adjacent samples overlapping, and never permanently
                // exclude the tail of a stable connection table.
                connections.sort_unstable_by_key(|c| c.id);
                let offset = (self.sample.fetch_add(1, Ordering::Relaxed) as usize / 16)
                    .wrapping_mul(512)
                    % connections.len();
                connections.rotate_left(offset);
            }
            result["rows"] = Value::Array(
                connections
                    .iter()
                    .take(1024)
                    .map(|c| {
                        use meow_common::AdapterType;
                        let route = c
                            .chains
                            .first()
                            .and_then(|leaf| table.proxies.get(leaf.as_ref()))
                            .map(|proxy| match proxy.adapter_type() {
                                AdapterType::Direct | AdapterType::Compatible => "direct",
                                AdapterType::Reject | AdapterType::RejectDrop => "reject",
                                _ => "proxy",
                            });
                        let rule = if matches!(c.rule.as_str(), "RULE-SET" | "RuleSet")
                            && !c.rule_payload.is_empty()
                        {
                            format!("{} ({})", c.rule, c.rule_payload)
                        } else {
                            c.rule.to_string()
                        };
                        json!({
                            "id":c.id,
                            "up":c.counters.upload.load(Ordering::Relaxed),
                            "down":c.counters.download.load(Ordering::Relaxed),
                            "chains":c.chains, "route":route,"rule":rule,"host":c.metadata.host
                        })
                    })
                    .collect(),
            );
        }
        result
    }
    fn members(&self, body: &[u8]) -> Result<Reply> {
        let names: HashSet<String> = serde_json::from_slice(body)?;
        let mut sources = HashMap::new();
        for provider in self.live.proxies.iter() {
            for member in provider.value().proxies() {
                if names.contains(member.name()) {
                    sources.insert(
                        Arc::as_ptr(&member) as *const () as usize,
                        provider.key().clone(),
                    );
                }
            }
        }
        let mut groups = HashMap::new();
        let snapshot = self.live.tunnel.route_snapshot();
        for (group, proxy) in snapshot.proxies.iter() {
            let Some(members) = proxy.member_proxies() else {
                continue;
            };
            let mut matches: HashMap<String, Vec<String>> = HashMap::new();
            for member in members {
                if names.contains(member.name()) {
                    let key = Arc::as_ptr(&member) as *const () as usize;
                    matches
                        .entry(member.name().into())
                        .or_default()
                        .push(sources.get(&key).cloned().unwrap_or_default());
                }
            }
            if !matches.is_empty() {
                groups.insert(group.to_string(), matches);
            }
        }
        Reply::json(json!(groups))
    }

    async fn handle(&self, command: Command) -> Result<Reply> {
        ensure!(
            !self.live.stopped.load(Ordering::Acquire)
                && !self.live.revoked.load(Ordering::Acquire),
            "Tunnel stopped"
        );
        let uri: Uri = command.path.parse()?;
        ensure!(
            uri.scheme().is_none()
                && uri.authority().is_none()
                && uri.path().starts_with('/')
                && !uri.path().starts_with("//"),
            "Invalid controller path"
        );
        let path = uri.path();
        let method = command.method.as_str();
        let body = STANDARD.decode(&command.body)?;
        match (method, path) {
            ("GET", "/proxycat/status") => {
                let since = uri
                    .query()
                    .and_then(|q| q.strip_prefix("since="))
                    .and_then(|i| i.parse().ok());
                return Reply::json(self.status(since, false));
            }
            ("GET", "/proxycat/web-url") => {
                ensure!(
                    !self.live.settings.read().disable_external_controller,
                    "Web interface disabled"
                );
                return Reply::json(json!(format!(
                    "http://127.0.0.1:9090/ui/#/setup?hostname=127.0.0.1&port=9090&secret={}",
                    self.live.token
                )));
            }
            ("GET", "/proxycat/applied-profile") => {
                return Ok(Reply::text(200, &self.live.settings.read().active_id))
            }
            ("POST", "/proxycat/dns-mapping") => {
                let ip = std::str::from_utf8(&body)?.parse()?;
                let host = self
                    .live
                    .tunnel
                    .resolver()
                    .reverse_lookup(ip)
                    .unwrap_or_default();
                return Reply::json(json!({"host":host,"enabled":true,"fake":false}));
            }
            ("POST", "/proxycat/group-members") => return self.members(&body),
            ("POST", "/proxycat/log-level") => {
                self.live.refresh_level()?;
                return Ok(Reply(204, vec![]));
            }
            ("POST", "/proxycat/reload") => {
                let grant = if body.is_empty() {
                    None
                } else {
                    Some(std::str::from_utf8(&body)?)
                };
                let result = self
                    .live
                    .reload(AVAILABLE.load(Ordering::Relaxed), grant)
                    .await;
                return Ok(match result {
                    Ok(()) => Reply(204, vec![]),
                    Err(e) => Reply::text(409, &format!("{e:#}")),
                });
            }
            _ => {}
        }
        ensure!(
            allowed(method, path, true),
            "Unsupported controller request"
        );
        let req = Request::builder()
            .method(method)
            .uri(uri)
            .header("authorization", format!("Bearer {}", self.live.token))
            .header("content-type", "application/json")
            .body(Body::from(body))?;
        let resp = self.live.router.clone().oneshot(req).await.unwrap();
        let status = resp.status().as_u16();
        Ok(Reply(
            status,
            to_bytes(resp.into_body(), OUTPUT_LIMIT)
                .await
                .map_err(|_| anyhow::anyhow!("Response too large"))?
                .to_vec(),
        ))
    }
}

fn has_traversal(path: &str) -> bool {
    if path.contains('\\') {
        return true;
    }
    path.split('/').any(|segment| {
        if matches!(segment, "." | "..") {
            return true;
        }
        match urlencoding::decode(segment) {
            Ok(decoded) => {
                decoded.contains('\0')
                    || decoded.contains('\\')
                    || decoded.split('/').any(|part| matches!(part, "." | ".."))
            }
            Err(_) => true,
        }
    })
}

fn allowed(method: &str, path: &str, native: bool) -> bool {
    if has_traversal(path) {
        return false;
    }
    if path == "/capture" || path.starts_with("/capture/") {
        return native && matches!(method, "GET" | "POST" | "DELETE");
    }
    if path.starts_with("/proxycat/") {
        return false;
    }
    match method {
        "GET" => {
            [
                "/version",
                "/proxies",
                "/group",
                "/providers/proxies",
                "/providers/rules",
                "/rules",
                "/connections",
                "/dns/query",
                "/dns/results",
                "/scripts",
                "/scripts/logs",
                "/statistics",
            ]
            .contains(&path)
                || [
                    "/proxies/",
                    "/group/",
                    "/providers/proxies/",
                    "/providers/rules/",
                    "/connections/",
                ]
                .iter()
                .any(|s| path.starts_with(s))
                || !native && matches!(path, "/" | "/configs" | "/memory" | "/traffic" | "/logs")
        }
        "PUT" => {
            path.starts_with("/proxies/")
                || path.starts_with("/providers/proxies/")
                || path.starts_with("/providers/rules/")
        }
        "DELETE" => {
            path.starts_with("/proxies/")
                || path == "/connections"
                || path.starts_with("/connections/")
        }
        "POST" => matches!(path, "/cache/dns/flush" | "/cache/fakeip/flush"),
        _ => false,
    }
}

async fn serve_one(mut stream: UnixStream, ep: Arc<Endpoint>) -> Result<()> {
    let size = stream.read_u32().await? as usize;
    ensure!(size <= INPUT_LIMIT, "Oversized request");
    let mut bytes = vec![0; size];
    stream.read_exact(&mut bytes).await?;
    let command: Command = serde_json::from_slice(&bytes)?;
    let reply = match timeout(command.deadline(), ep.handle(command)).await {
        Ok(Ok(reply)) => reply,
        Ok(Err(_)) => Reply::text(400, "Invalid controller request"),
        Err(_) => Reply::text(504, "Controller request timed out"),
    };
    ensure!(reply.1.len() <= OUTPUT_LIMIT, "Oversized response");
    stream.write_u16(reply.0).await?;
    stream.write_u32(reply.1.len() as u32).await?;
    stream.write_all(&reply.1).await?;
    Ok(())
}

fn client(root: &Path, args: &Value) -> Result<Value> {
    let req: Command = serde_json::from_value(args.clone())?;
    let bytes = serde_json::to_vec(&req)?;
    ensure!(bytes.len() <= INPUT_LIMIT, "Request too large");
    runtime().block_on(async move {
        timeout(req.deadline() + Duration::from_secs(1), async {
            let mut stream = UnixStream::connect(root.join("m.sock")).await?;
            stream.write_u32(bytes.len() as u32).await?;
            stream.write_all(&bytes).await?;
            let status = stream.read_u16().await?;
            let len = stream.read_u32().await? as usize;
            ensure!(len <= OUTPUT_LIMIT, "Oversized response");
            let mut body = vec![0; len];
            stream.read_exact(&mut body).await?;
            anyhow::Ok(json!({"status":status,"body":STANDARD.encode(body)}))
        })
        .await?
    })
}

struct CancellableIo {
    inner: TcpStream,
    token: CancellationToken,
    cancelled: Pin<Box<WaitForCancellationFutureOwned>>,
    _guard: mpsc::Sender<()>,
}

impl CancellableIo {
    fn new(inner: TcpStream, token: CancellationToken, guard: mpsc::Sender<()>) -> Self {
        let cancelled = Box::pin(token.clone().cancelled_owned());
        Self {
            inner,
            token,
            cancelled,
            _guard: guard,
        }
    }

    fn check_cancelled(&mut self, cx: &mut TaskContext<'_>) -> std::io::Result<()> {
        if self.token.is_cancelled() || self.cancelled.as_mut().poll(cx).is_ready() {
            return Err(std::io::Error::new(
                std::io::ErrorKind::ConnectionAborted,
                "Web controller stopped",
            ));
        }
        Ok(())
    }
}

impl AsyncRead for CancellableIo {
    fn poll_read(
        mut self: Pin<&mut Self>,
        cx: &mut TaskContext<'_>,
        buf: &mut ReadBuf<'_>,
    ) -> Poll<std::io::Result<()>> {
        if let Err(err) = self.check_cancelled(cx) {
            return Poll::Ready(Err(err));
        }
        Pin::new(&mut self.inner).poll_read(cx, buf)
    }
}

impl AsyncWrite for CancellableIo {
    fn poll_write(
        mut self: Pin<&mut Self>,
        cx: &mut TaskContext<'_>,
        buf: &[u8],
    ) -> Poll<std::io::Result<usize>> {
        if let Err(err) = self.check_cancelled(cx) {
            return Poll::Ready(Err(err));
        }
        Pin::new(&mut self.inner).poll_write(cx, buf)
    }

    fn poll_flush(mut self: Pin<&mut Self>, cx: &mut TaskContext<'_>) -> Poll<std::io::Result<()>> {
        if let Err(err) = self.check_cancelled(cx) {
            return Poll::Ready(Err(err));
        }
        Pin::new(&mut self.inner).poll_flush(cx)
    }

    fn poll_shutdown(
        mut self: Pin<&mut Self>,
        cx: &mut TaskContext<'_>,
    ) -> Poll<std::io::Result<()>> {
        if let Err(err) = self.check_cancelled(cx) {
            return Poll::Ready(Err(err));
        }
        Pin::new(&mut self.inner).poll_shutdown(cx)
    }
}

struct WebServer {
    cancel: CancellationToken,
    task: JoinHandle<()>,
}

impl WebServer {
    async fn stop(self) {
        self.cancel.cancel();
        let _ = self.task.await;
    }
}

struct Server {
    endpoint: Arc<Endpoint>,
    worker: JoinHandle<()>,
    web: Option<WebServer>,
}
static SERVER: Mutex<Option<Server>> = Mutex::new(None);

pub fn start(live: Arc<Live>) -> Result<()> {
    let mut server = SERVER.lock();
    ensure!(server.is_none(), "Controller already active");
    let socket = live.root.join("m.sock");
    if let Ok(info) = socket.symlink_metadata() {
        ensure!(info.file_type().is_socket(), "Invalid socket path");
        std::fs::remove_file(&socket)?;
    }
    let _enter = runtime().enter();
    let listener = UnixListener::bind(&socket)?;
    std::fs::set_permissions(&socket, std::fs::Permissions::from_mode(0o600))?;
    let (up_total, down_total) = live.tunnel.statistics().snapshot();
    let endpoint = Arc::new(Endpoint {
        live,
        history: Mutex::new(History::default()),
        traffic: Mutex::new(TrafficSample {
            up: 0,
            down: 0,
            up_total,
            down_total,
        }),
        epoch: uuid::Uuid::new_v4().to_string(),
        sample: AtomicU64::new(0),
    });
    let web = if endpoint.live.settings.read().disable_external_controller {
        None
    } else {
        let listener = std::net::TcpListener::bind((std::net::Ipv4Addr::LOCALHOST, 9090))?;
        listener.set_nonblocking(true)?;
        Some(web_task(&endpoint.live, TcpListener::from_std(listener)?))
    };
    let ep = endpoint.clone();
    let mut logs = endpoint.live.subscribe_logs();
    let worker = tokio::spawn(async move {
        let mut clients = JoinSet::new();
        let mut interval = tokio::time::interval(Duration::from_secs(1));
        interval.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);
        loop {
            tokio::select! {
                biased;
                _ = ep.live.shutdown.cancelled() => break,
                _ = interval.tick() => {
                    ep.sample_traffic();
                    if ep.live.revoked.load(Ordering::Acquire) {
                        break;
                    }
                },
                event = logs.recv() => match event {
                    Ok(log) => ep.history.lock().append(log),
                    Err(RecvError::Closed) => break,
                    Err(RecvError::Lagged(_)) => {}
                },
                next = listener.accept(), if clients.len() < 24 => {
                    match next {
                        Ok((socket, _)) => {
                            let endpoint = ep.clone();
                            clients.spawn(async move {
                                let _ = timeout(Duration::from_secs(125), serve_one(socket, endpoint)).await;
                            });
                        }
                        Err(_) => tokio::time::sleep(Duration::from_millis(200)).await,
                    }
                }
                _ = clients.join_next(), if !clients.is_empty() => {}
            }
        }
    });
    *server = Some(Server {
        endpoint,
        worker,
        web,
    });
    Ok(())
}

fn web_task(live: &Arc<Live>, listener: TcpListener) -> WebServer {
    let weak = Arc::downgrade(live);
    let app = live.router.clone().layer(axum::middleware::from_fn(
        move |req: Request<Body>, next: axum::middleware::Next| {
            let weak = weak.clone();
            async move {
                let path = req.uri().path();
                let visible = weak.upgrade().is_some_and(|live| {
                    !live.stopped.load(Ordering::Acquire)
                        && !live.revoked.load(Ordering::Acquire)
                        && !live.settings.read().disable_external_controller
                });
                if !visible
                    || has_traversal(path)
                    || !(allowed(req.method().as_str(), path, false)
                        || (req.method() == "GET" && (path == "/ui" || path.starts_with("/ui/"))))
                {
                    return StatusCode::FORBIDDEN.into_response();
                }
                next.run(req).await
            }
        },
    ));
    let cancel = live.shutdown.child_token();
    let task_cancel = cancel.clone();
    let task = tokio::spawn(async move {
        let (guard_tx, mut guard_rx) = mpsc::channel::<()>(1);
        let mut conns = JoinSet::new();
        loop {
            tokio::select! {
                biased;
                _ = task_cancel.cancelled() => break,
                next = listener.accept() => {
                    match next {
                        Ok((stream, _)) => {
                            let io = TokioIo::new(CancellableIo::new(
                                stream,
                                task_cancel.clone(),
                                guard_tx.clone(),
                            ));
                            let service = TowerToHyperService::new(app.clone());
                            let conn_cancel = task_cancel.clone();
                            conns.spawn(async move {
                                let conn = hyper::server::conn::http1::Builder::new()
                                    .serve_connection(io, service)
                                    .with_upgrades();
                                tokio::select! {
                                    biased;
                                    _ = conn_cancel.cancelled() => {}
                                    _ = conn => {}
                                }
                            });
                        }
                        Err(_) => {
                            tokio::select! {
                                biased;
                                _ = task_cancel.cancelled() => break,
                                _ = tokio::time::sleep(Duration::from_millis(200)) => {}
                            }
                        }
                    }
                }
                _ = conns.join_next(), if !conns.is_empty() => {}
            }
        }
        drop(listener);
        drop(guard_tx);
        conns.abort_all();
        while conns.join_next().await.is_some() {}
        let _ = timeout(Duration::from_secs(2), guard_rx.recv()).await;
    });
    WebServer { cancel, task }
}

/// Bind a replacement before publishing the change. The dispatcher only
/// permits this operation when a live private command session owns the API.
pub async fn bind_web(enable: bool) -> Result<Option<TcpListener>> {
    if !enable {
        return Ok(None);
    }
    Ok(Some(
        TcpListener::bind((std::net::Ipv4Addr::LOCALHOST, 9090)).await?,
    ))
}
pub async fn change_web(listener: Option<TcpListener>) {
    let old = {
        let mut server = SERVER.lock();
        server.as_mut().and_then(|server| server.web.take())
    };
    if let Some(task) = old {
        task.stop().await;
    }
    if let Some(listener) = listener {
        let mut server = SERVER.lock();
        if let Some(server) = server.as_mut() {
            if !server.endpoint.live.stopped.load(Ordering::Acquire)
                && !server.endpoint.live.revoked.load(Ordering::Acquire)
            {
                server.web = Some(web_task(&server.endpoint.live, listener));
            }
        }
    }
}
pub fn stop() {
    let Some(s) = SERVER.lock().take() else {
        return;
    };
    let path = s.endpoint.live.root.join("m.sock");
    runtime().block_on(async move {
        if let Some(web) = s.web {
            web.stop().await;
        }
        s.worker.abort();
        let _ = s.worker.await;
    });
    let _ = std::fs::remove_file(path);
    AVAILABLE.store(0, Ordering::Relaxed);
    RESIDENT.store(0, Ordering::Relaxed);
}
pub fn dispatch(op: &str, args: &Value) -> Result<Value> {
    match op {
        "ipc" => client(
            Path::new(args["root"].as_str().context("Missing root")?),
            args,
        ),
        "grants" => {
            let live = session::current().context("No running tunnel")?;
            live.check_grants();
            Ok(json!(!live.revoked.load(Ordering::Acquire)))
        }
        "memory" => {
            RESIDENT.store(args["resident"].as_u64().unwrap_or(0), Ordering::Relaxed);
            AVAILABLE.store(args["available"].as_u64().unwrap_or(0), Ordering::Relaxed);
            Ok(Value::Null)
        }
        "sample" => {
            let ep = SERVER
                .lock()
                .as_ref()
                .context("No session")?
                .endpoint
                .clone();
            Ok(ep.status(args["since"].as_u64(), true))
        }
        _ => bail!("Unknown control operation"),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn deny_public_control_writes_and_capture() {
        for (method, path) in [
            ("PUT", "/configs"),
            ("POST", "/rules"),
            ("POST", "/api/config/save"),
            ("GET", "/proxycat/status"),
            ("POST", "/capture"),
            ("GET", "/capture/saved"),
        ] {
            assert!(!allowed(method, path, false));
        }
        assert!(allowed("POST", "/capture", true));
        assert!(!allowed("PUT", "/configs", true));
    }

    #[test]
    fn allowed_permits_double_dot_names_and_blocks_traversal() {
        for (method, path, native) in [
            ("GET", "/proxies/HK..01", true),
            ("PUT", "/proxies/HK..01", false),
            ("GET", "/proxies/HK%2E%2E01", true),
            ("GET", "/group/Auto..Select/delay", false),
            ("GET", "/providers/proxies/Sub..1/HK..01/healthcheck", true),
            ("PUT", "/providers/rules/Rules..v2", false),
            ("GET", "/proxies/US%2FWest", true),
        ] {
            assert!(allowed(method, path, native), "{method} {path}");
        }
        for (method, path, native) in [
            ("GET", "/proxies/../configs", true),
            ("GET", "/proxies/./configs", false),
            ("GET", "/proxies/%2e%2e/configs", true),
            ("GET", "/proxies/%2E/configs", false),
            ("GET", "/proxies/..%2fconfigs", true),
            ("GET", "/proxies/%2e%2e%2fconfigs", false),
            ("GET", "/proxies/a%5cb", true),
            ("GET", "/proxies/a\\b", true),
            ("GET", "/capture/../configs", true),
            ("GET", "/proxies/%ff", true),
        ] {
            assert!(!allowed(method, path, native), "{method} {path}");
        }
        assert!(has_traversal("/ui/../configs"));
        assert!(has_traversal("/ui/%2e%2e/configs"));
        assert!(!has_traversal("/ui/assets/app..v2.js"));
    }

    #[test]
    fn endpoint_traffic_sampling_is_independent_of_tunnel_sample_traffic() {
        let _serial = crate::packet_flow::TEST_SERIAL.lock();
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path();
        let id = "BB4BA329-3C2C-4F94-9FEE-E8BCDB7C1C3E";
        std::fs::create_dir(root.join("Profiles")).unwrap();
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

        session::prepare_session_for_test(root).unwrap();
        let live = session::current().unwrap();
        let stats = live.tunnel.statistics();
        let ep = Endpoint {
            live: live.clone(),
            history: Mutex::new(History::default()),
            traffic: Mutex::new(TrafficSample::default()),
            epoch: "test".into(),
            sample: AtomicU64::new(0),
        };

        stats.add_upload(1000);
        stats.add_download(2500);
        // Simulate Web UI `/traffic` ticking first.
        stats.sample_traffic();
        assert_eq!(stats.traffic_snapshot(), (1000, 2500, 1000, 2500));

        // Endpoint's own 1s tick must still observe the full 1000/2500 window.
        ep.sample_traffic();
        let status = ep.status(None, false);
        assert_eq!(status["up"], 1000);
        assert_eq!(status["down"], 2500);
        assert_eq!(status["upTotal"], 1000);
        assert_eq!(status["downTotal"], 2500);

        // Next window: Endpoint ticks first; `/traffic` window must not be split.
        stats.add_upload(400);
        stats.add_download(600);
        ep.sample_traffic();
        let status = ep.status(None, false);
        assert_eq!(status["up"], 400);
        assert_eq!(status["down"], 600);
        assert_eq!(status["upTotal"], 1400);
        assert_eq!(status["downTotal"], 3100);
        assert_eq!(stats.traffic_snapshot(), (1000, 2500, 1000, 2500));

        stats.sample_traffic();
        assert_eq!(stats.traffic_snapshot(), (400, 600, 1400, 3100));

        session::stop();
    }
}
