use super::{lifecycle::prepare_session, *};
use crate::runtime;
use serde_json::{json, Value};
use std::{path::Path, sync::atomic::Ordering};

pub(crate) const TEST_PROFILE_ID: &str = "BB4BA329-3C2C-4F94-9FEE-E8BCDB7C1C3E";
pub(crate) const TEST_MODULE_ID: &str = "C762813C-00FF-48CA-9AB4-9D996A409CD7";

pub(crate) struct TestWorkspace {
    _dir: tempfile::TempDir,
    pub(crate) profile_id: &'static str,
}

impl TestWorkspace {
    pub(crate) fn new(yaml: &str, disable_external_controller: bool) -> Self {
        let dir = tempfile::tempdir().unwrap();
        let ws = Self {
            _dir: dir,
            profile_id: TEST_PROFILE_ID,
        };
        std::fs::create_dir(ws.root().join("Profiles")).unwrap();
        ws.write_settings(&json!({
            "activeProfileID": ws.profile_id,
            "disableExternalController": disable_external_controller,
        }));
        ws.write_index(&json!([{"id": ws.profile_id, "fileName": "a.yaml"}]));
        ws.write_profile("a.yaml", yaml);
        ws
    }

    pub(crate) fn root(&self) -> &Path {
        self._dir.path()
    }

    pub(crate) fn write_settings(&self, settings: &Value) {
        std::fs::write(
            self.root().join("runtime_settings.json"),
            settings.to_string(),
        )
        .unwrap();
    }

    pub(crate) fn write_index(&self, entries: &Value) {
        std::fs::write(self.root().join("Profiles/index.json"), entries.to_string()).unwrap();
    }

    pub(crate) fn write_profile(&self, file_name: &str, yaml: &str) {
        std::fs::write(self.root().join("Profiles").join(file_name), yaml).unwrap();
    }

    pub(crate) fn write_modules(&self, raw: &[u8]) {
        std::fs::write(self.root().join("surge.json"), raw).unwrap();
    }

    pub(crate) fn init_identity(&self) -> Value {
        std::fs::create_dir_all(self.root().join("Private")).unwrap();
        crate::identity::identity(self.root(), true).unwrap()
    }

    pub(crate) fn grant(
        &self,
        profile_id: &str,
        catalog: &[&Value],
        fingerprint: &Value,
    ) -> String {
        crate::surge::dispatch(
            "surge.grant",
            &json!({
                "profileID": profile_id,
                "catalog": catalog,
                "caFingerprint": fingerprint,
            }),
            self.root(),
        )
        .unwrap()
        .as_str()
        .unwrap()
        .to_owned()
    }

    pub(crate) fn install_https_module(&self, source: &str) -> String {
        let cert = self.init_identity();
        let module = json!({
            "id": TEST_MODULE_ID,
            "enabled": true,
            "allowPolicy": true,
            "allowHTTPS": true,
            "caFingerprint": cert["sha256"],
            "source": source,
        });
        self.write_modules(&serde_json::to_vec(&[&module]).unwrap());
        self.grant(self.profile_id, &[&module], &cert["sha256"])
    }
}

pub(crate) fn wait_until(timeout: Duration, label: &str, mut cond: impl FnMut() -> bool) {
    let deadline = std::time::Instant::now() + timeout;
    while !cond() {
        assert!(std::time::Instant::now() < deadline, "{label}");
        std::thread::sleep(Duration::from_millis(10));
    }
}

#[test]
fn prepared_routes_and_invalid_reload_are_transactional() {
    let _serial = crate::packet_flow::TEST_SERIAL.lock();
    let ws = TestWorkspace::new("rules: ['MATCH,DIRECT']", true);
    let root = ws.root();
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
    let detail = crate::control::dispatch("sample", &json!({})).unwrap();
    assert_eq!(detail["upTotal"], 1234);
    let get = |path: &str| {
        crate::control::dispatch("ipc", &json!({"root":root,"path":path,"method":"GET"})).unwrap()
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
    let first = ws.profile_id;
    let second = TEST_MODULE_ID;
    let unchanged = || {
        assert!(Arc::ptr_eq(&saved, &live.tunnel.route_snapshot()));
        assert_eq!(live.settings.read().active_id, first);
        assert_eq!(applied(), first.as_bytes());
        assert_eq!(serde_json::to_value(&live.plan).unwrap(), plan);
    };
    live.verify_revision().unwrap();
    ws.write_index(&json!([
        {"id": first, "fileName": "a.yaml"},
        {"id": second, "fileName": "b.yaml"},
    ]));
    ws.write_settings(&json!({"activeProfileID": second}));
    assert!(live.verify_revision().is_err());
    ws.write_profile("b.yaml", "rules: ['MATCH,no-such-target']");
    assert!(runtime().block_on(live.reload(0, None)).is_err());
    unchanged();
    ws.write_profile(
        "b.yaml",
        "global-ua: \"bad\\r\\nua\"\nrules: ['MATCH,REJECT']",
    );
    assert!(runtime().block_on(live.reload(0, None)).is_err());
    unchanged();
    ws.write_profile(
        "b.yaml",
        "tun: {loopback-address: [10.7.0.1]}\nrules: ['MATCH,REJECT']",
    );
    assert_eq!(
        runtime()
            .block_on(live.reload(0, None))
            .unwrap_err()
            .to_string(),
        "ROUTES_RECONNECT"
    );
    unchanged();
    ws.write_profile(
        "b.yaml",
        "tun: {dns-mode: disabled}\nrules: ['MATCH,REJECT']",
    );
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
    ws.write_profile("b.yaml", &large);
    assert_eq!(
        runtime()
            .block_on(live.reload(12 << 20, None))
            .unwrap_err()
            .to_string(),
        "RELOAD_MEMORY"
    );
    unchanged();
    std::fs::write(root.join("Working/cache.yaml"), vec![0; 1 << 20]).unwrap();
    ws.write_profile(
        "b.yaml",
        "rule-providers: {local: {type: file, behavior: domain, path: cache.yaml}}\nrules: ['MATCH,REJECT']",
    );
    assert_eq!(
        runtime()
            .block_on(live.reload(10 << 20, None))
            .unwrap_err()
            .to_string(),
        "RELOAD_MEMORY"
    );
    unchanged();
    ws.write_profile("b.yaml", "rules: ['MATCH,REJECT']");
    runtime().block_on(live.reload(12 << 20, None)).unwrap();
    assert!(!Arc::ptr_eq(&saved, &live.tunnel.route_snapshot()));
    assert_eq!(live.settings.read().active_id, second);
    assert_eq!(applied(), second.as_bytes());
    live.verify_revision().unwrap();
    let post = |path: &str, payload: &[u8]| {
        crate::control::dispatch(
            "ipc",
            &json!({
                "root": root,
                "path": path,
                "method": "POST",
                "body": STANDARD.encode(payload),
            }),
        )
        .unwrap()
    };
    let decode = |response: Value| -> Value {
        assert_eq!(response["status"], 200, "{response}");
        let data = STANDARD.decode(response["body"].as_str().unwrap()).unwrap();
        serde_json::from_slice(&data).unwrap()
    };
    let cert = ws.init_identity();
    let mut record = json!({
        "id": first,
        "enabled": true,
        "allowPolicy": true,
        "allowHTTPS": true,
        "caFingerprint": cert["sha256"],
        "source": "[Rule]\nDOMAIN,example.test,DIRECT\n[MITM]\nhostname = api.example.test",
    });
    let write = |item: &Value| ws.write_modules(&serde_json::to_vec(&[item]).unwrap());
    let wrong_profile = ws.grant(first, &[&record], &cert["sha256"]);
    let mut previous = record.clone();
    previous["source"] = json!("[MITM]\nhostname = previous.test");
    let stale = ws.grant(second, &[&previous], &cert["sha256"]);
    let verified = ws.grant(second, &[&record], &cert["sha256"]);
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
    record["name"] = json!("renamed");
    write(&record);
    live.check_grants();
    assert!(!live.revoked.load(Ordering::Acquire));
    record["source"] = json!("[Rule]\nDOMAIN,example.test,DIRECT");
    record["allowHTTPS"] = json!(false);
    write(&record);
    runtime().block_on(live.reload(0, None)).unwrap();
    assert!(live.tunnel.route_snapshot().https.is_none());
    assert_eq!(decode(get("/capture")), Value::Null);
    ws.write_modules(b"[]");
    // The production watcher deliberately yields to an active mutation.
    // Other tests can hold the kernel's process-wide offline validation
    // lock, so exercise repeat checks until the watcher gets a turn.
    wait_until(Duration::from_secs(10), "grant check did not run", || {
        crate::control::dispatch("grants", &Value::Null).unwrap() == false
    });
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
    let ws = TestWorkspace::new("rules: ['MATCH,DIRECT']", true);
    let grant = ws.install_https_module(
        "[Rule]\nDOMAIN,example.test,REJECT\n[MITM]\nhostname = api.example.test",
    );

    prepare_session(ws.root(), 0, Some(&grant)).unwrap();
    let live = current().unwrap();
    assert!(live.tunnel.route_snapshot().https.is_some());
    assert_eq!(live.tunnel.route_snapshot().rules.len(), 2);

    crate::packet_flow::start(live.tunnel.clone(), live.plan.clone(), 1, discard).unwrap();
    // Minimal valid 20-byte IPv4 header (version 4, IHL 5, total length 20).
    let frame = [
        0x45, 0, 0, 20, 0, 0, 0, 0, 64, 17, 0, 0, 198, 18, 0, 1, 198, 18, 0, 2,
    ];
    assert!(crate::packet_flow::ingest(1, &frame));

    ws.write_modules(b"[]");
    wait_until(
        Duration::from_secs(10),
        "grant revocation check did not run",
        || {
            live.check_grants();
            live.revoked.load(Ordering::Acquire)
        },
    );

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
    let ws = TestWorkspace::new("rules: ['MATCH,DIRECT']", true);

    // 1) change_web(None) closes active WebSocket + chunked stream and frees the address
    //    immediately so rapid rebind does not hit EADDRINUSE.
    prepare_session(ws.root(), 0, None).unwrap();
    let live = current().unwrap();
    crate::control::start(live.clone()).unwrap();
    live.settings.write().disable_external_controller = false;
    // Start attached to an ephemeral localhost port to avoid host port-9090 conflicts.
    let addr = runtime().block_on(async {
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();
        crate::control::change_web(Some(listener)).await;
        let ws_conn = open_logs_ws(addr, &live.token).await;
        let chunked = open_logs_chunked(addr, &live.token).await;
        crate::control::change_web(None).await;
        assert_closed_promptly(ws_conn, "change_web(None) ws").await;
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
    let grant = ws.install_https_module(
        "[Rule]\nDOMAIN,example.test,REJECT\n[MITM]\nhostname = api.example.test",
    );

    prepare_session(ws.root(), 0, Some(&grant)).unwrap();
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
    ws.write_modules(b"[]");
    wait_until(
        Duration::from_secs(10),
        "grant revocation did not trigger",
        || {
            live.check_grants();
            live.revoked.load(Ordering::Acquire)
        },
    );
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
    let ws = TestWorkspace::new(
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
        true,
    );
    let work = ws.root().join("Working");
    std::fs::create_dir_all(&work).unwrap();
    std::fs::write(work.join("rules.yaml"), "payload: ['example.org']").unwrap();
    std::fs::write(
        work.join("nodes.yaml"),
        "proxies:\n  - {name: P1, type: direct}\n",
    )
    .unwrap();

    prepare_session(ws.root(), 0, None).unwrap();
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
    prepare_session(ws.root(), 0, None).unwrap();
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
