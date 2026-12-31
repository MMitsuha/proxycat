use super::*;
use crate::session::tests::TestWorkspace;

#[test]
fn deny_public_control_writes_and_capture() {
    for (method, path) in [
        ("PUT", "/configs"),
        ("POST", "/rules"),
        ("POST", "/api/config/save"),
        ("GET", "/proxycat/status"),
        ("POST", "/capture"),
        ("GET", "/capture/saved"),
        ("GET", "/scripts"),
        ("GET", "/dns/results"),
        ("GET", "/statistics"),
    ] {
        assert!(!allowed(method, path, false), "{method} {path}");
    }
    for path in ["/scripts", "/dns/results", "/statistics"] {
        assert!(!allowed("GET", path, true), "GET {path}");
    }
    assert!(allowed("GET", "/scripts/logs", true));
    assert!(allowed("GET", "/scripts/logs", false));
    assert!(allowed("POST", "/cache/dns/flush", true));
    assert!(allowed("POST", "/cache/dns/flush", false));
    assert!(!allowed("POST", "/cache/fakeip/flush", true));
    assert!(allowed("POST", "/cache/fakeip/flush", false));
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
    let ws = TestWorkspace::new("rules: ['MATCH,DIRECT']", true);

    session::prepare_session_for_test(ws.root()).unwrap();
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

    // Reverse DNS mapping returns only the resolved host field.
    live.tunnel.resolver().preload_cache(
        "echo.test",
        &["192.0.2.55".parse().unwrap()],
        Duration::from_secs(60),
    );
    let reply = runtime()
        .block_on(ep.handle(Command {
            method: "POST".into(),
            path: "/proxycat/dns-mapping".into(),
            body: STANDARD.encode("192.0.2.55"),
            timeout_ms: 5000,
        }))
        .unwrap();
    assert_eq!(reply.0, 200);
    let body: Value = serde_json::from_slice(&reply.1).unwrap();
    assert_eq!(body, json!({ "host": "echo.test" }));

    session::stop();
}
