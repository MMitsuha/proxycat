use super::{
    snapshot::{Budget, Source},
    *,
};
use anyhow::Result;
use serde_json::Value;
use std::{path::Path, sync::Arc};

fn plan(yaml: &str, ios: bool) -> Result<NetworkPlan> {
    Ok(parse(yaml, &Settings::default(), ios)?.1)
}

#[test]
fn provider_writes_do_not_overlap_app_storage() {
    for path in [
        "./ui/app.js",
        "UI/index.html",
        "capture/x",
        "selector-cache.json",
        "GeoLite2-ASN.mmdb",
        "../Private/identity.json",
        "cache/../ui/file",
        "/tmp/file",
    ] {
        let yaml = format!("proxy-providers:\n  test: {{type: http, url: 'https://example.test/x', path: '{path}'}}\nrules: ['MATCH,DIRECT']");
        assert!(plan(&yaml, true).is_err(), "{path}");
        assert!(plan(&yaml.replace(path, "./providers/a.yaml"), true).is_ok());
    }
}

#[test]
fn platform_routes_are_never_widened() {
    let yaml = "proxycat-ios-route-mode: profile\ntun: {route-address: ['10.7.0.1/32'], loopback-address: [10.7.0.1]}\nrules: ['MATCH,DIRECT']";
    let scoped = plan(yaml, true).unwrap();
    assert!(scoped.scoped && scoped.ipv6.is_empty());
    assert_eq!(scoped.ipv4[0].address.to_string(), "10.7.0.1");
    assert!(plan(yaml, false).is_err());
    assert!(plan("proxycat-ios-route-mode: profile", true).is_err());
    for routes in [
        "[]",
        "['10.7.0.1/33']",
        "['not-a-cidr']",
        "['2001:db8::/129']",
    ] {
        let yaml = format!("proxycat-ios-route-mode: profile\ntun: {{route-address: {routes}}}");
        assert!(plan(&yaml, true).is_err(), "{routes}");
    }
    assert!(plan("tun: {dns-hijack: [bogus]}", true).is_err());
    let full = plan("rules: ['MATCH,DIRECT']", true).unwrap();
    assert_eq!(full.ipv4[0].mask.to_string(), "0.0.0.0");
    assert_eq!(full.ipv6[0].bits, 0);
}

#[test]
fn network_plan_omits_internal_fields_when_serialized_but_compares_them() {
    let base = plan("rules: ['MATCH,DIRECT']", true).unwrap();
    let json = serde_json::to_value(&base).unwrap();
    let obj = json.as_object().unwrap();
    assert!(!obj.contains_key("loopback"));
    assert!(!obj.contains_key("dns"));
    assert_eq!(obj["installDns"], true);
    assert_eq!(obj["scoped"], false);

    let with_loopback = plan(
        "tun: {loopback-address: [10.7.0.1]}\nrules: ['MATCH,DIRECT']",
        true,
    )
    .unwrap();
    assert_ne!(base, with_loopback);
    let with_hijack = plan(
        "tun: {dns-hijack: ['udp://any:53']}\nrules: ['MATCH,DIRECT']",
        true,
    )
    .unwrap();
    assert_ne!(base, with_hijack);
}

#[test]
fn controller_keys_are_all_stripped_on_parse() {
    let yaml = r#"
external-controller: 127.0.0.1:9090
external-controller-tls: 127.0.0.1:9443
external-controller-unix: /tmp/meow.sock
external-controller-pipe: \\.\pipe\meow
external-controller-cors:
  allow-origins: ['*']
external-ui: ui
external-ui-name: dashboard
external-ui-url: https://example.test/ui.zip
secret: s3cr3t
rules: ['MATCH,DIRECT']
"#;
    let (raw, _) = parse(yaml, &Settings::default(), false).unwrap();
    assert!(raw.external_controller.is_none());
    assert!(raw.external_controller_tls.is_none());
    assert!(raw.external_controller_unix.is_none());
    assert!(raw.external_controller_pipe.is_none());
    assert!(raw.external_controller_cors.is_none());
    assert!(raw.external_ui.is_none());
    assert!(raw.external_ui_name.is_none());
    assert!(raw.external_ui_url.is_none());
    assert!(raw.secret.is_none());
    assert_eq!(CONTROLLER_KEYS.len(), 9);
}

#[test]
fn system_dns_and_protocol_specific_interception_are_explicit() {
    let dns4 = "198.18.0.2:53".parse().unwrap();
    let dns6 = "[fd00:7f::2]:53".parse().unwrap();
    let public = "192.0.2.8:53".parse().unwrap();
    for mode in ["", "hijack"] {
        let full = plan(&format!("tun: {{dns-mode: '{mode}'}}"), true).unwrap();
        assert!(full.install_dns);
        for tcp in [false, true] {
            assert!(full.hijack(dns4, tcp) && full.hijack(dns6, tcp));
            assert!(!full.hijack(public, tcp));
        }
    }
    for scope in ["", "proxycat-ios-route-mode: profile\n"] {
        let build = |args: &str| {
            plan(
                &format!("{scope}tun: {{route-address: ['10.7.0.1/32'], {args}}}"),
                true,
            )
        };
        let disabled = build("dns-mode: disabled").unwrap();
        assert!(!disabled.install_dns);
        for tcp in [false, true] {
            assert!(!disabled.hijack(dns4, tcp) && !disabled.hijack(dns6, tcp));
            assert!(!disabled.hijack(public, tcp));
            let proto = if tcp { "tcp" } else { "udp" };
            let rule = format!("dns-hijack: ['{proto}://any:53']");
            let custom = build(&format!("dns-mode: hijack, {rule}")).unwrap();
            assert_eq!(custom.install_dns, scope.is_empty());
            assert!(custom.hijack(public, tcp));
            assert!(!custom.hijack(public, !tcp));
            assert!(!custom.hijack("192.0.2.8:54".parse().unwrap(), tcp));
            assert!(build(&format!("dns-mode: disabled, {rule}")).is_err());
            assert!(build(&format!("dns-mode: native, {rule}")).is_err());
        }
        assert!(build("dns-mode: native").is_err());
        assert!(build("dns-mode: invalid").is_err());
    }
}

#[test]
fn candidate_files_are_charged_before_decoding() {
    let tmp = tempfile::tempdir().unwrap();
    let root = tmp.path();
    std::fs::create_dir(root.join("Profiles")).unwrap();
    std::fs::write(
        root.join("runtime_settings.json"),
        r#"{"activeProfileID":"BB4BA329-3C2C-4F94-9FEE-E8BCDB7C1C3E"}"#,
    )
    .unwrap();
    std::fs::write(root.join("Profiles/index.json"), "[]").unwrap();
    // Invalid bytes would produce a decoding error if they were loaded.
    for file in ["surge.json", "Profiles/index.json", "runtime_settings.json"] {
        let path = root.join(file);
        let previous = std::fs::read(&path).ok();
        std::fs::write(&path, vec![0xff; 512 << 10]).unwrap();
        assert_eq!(
            load(root, 7 << 20).err().unwrap().to_string(),
            "RELOAD_MEMORY"
        );
        if let Some(bytes) = previous {
            std::fs::write(path, bytes).unwrap();
        } else {
            std::fs::remove_file(path).unwrap();
        }
    }
}

#[test]
fn profile_may_not_configure_interception() {
    for extra in [
        "mitm: {enable: false}",
        "module: [https://example.test/a]",
        "script: []",
        "surge-mitm: {}",
        "module: []",
        "surge-modules: []",
        "mitm: null",
    ] {
        assert!(
            plan(&format!("rules: ['MATCH,DIRECT']\n{extra}"), true).is_err(),
            "{extra}"
        );
    }
}

#[test]
fn malformed_snapshot_or_escaping_name_error_before_start() {
    let tmp = tempfile::tempdir().unwrap();
    let root = tmp.path();
    assert!(load(root, u64::MAX).is_err());
    std::fs::write(
        root.join("runtime_settings.json"),
        r#"{"activeProfileID":"BB4BA329-3C2C-4F94-9FEE-E8BCDB7C1C3E"}"#,
    )
    .unwrap();
    std::fs::create_dir(root.join("Profiles")).unwrap();
    std::fs::write(
        root.join("Profiles/index.json"),
        r#"[{"id":"BB4BA329-3C2C-4F94-9FEE-E8BCDB7C1C3E","fileName":"../settings.yaml"}]"#,
    )
    .unwrap();
    std::fs::write(root.join("settings.yaml"), "rules: ['MATCH,DIRECT']").unwrap();
    assert!(load(root, u64::MAX).is_err());
}

#[test]
fn reject_missing_conditional_fallback_in_root_or_nested_rules() -> Result<()> {
    let root = tempfile::tempdir()?;
    let top = "rules: ['SUB-RULE,(NETWORK,tcp),block,Absent']\nsub-rules: {block: []}";
    let nested = "rules: ['SUB-RULE,block']\nsub-rules:\n  block: ['SUB-RULE,(DOMAIN,x),inner,Absent']\n  inner: []";
    for yaml in [top, nested] {
        for ios in [false, true] {
            let check =
                |text: &str| validate(parse(text, &Settings::default(), ios)?.0, root.path());
            let error = check(yaml).unwrap_err();
            assert!(error.to_string().contains("Absent"), "{error:#}");
            check(&yaml.replace("Absent", "DIRECT"))?;
        }
    }
    Ok(())
}

#[test]
fn saving_offline_does_not_certify_runtime_dependencies() -> Result<()> {
    let tmp = tempfile::tempdir()?;
    let work = tmp.path().join("Working");
    std::fs::create_dir_all(work.join("rule-providers"))?;
    let yaml = r#"rule-providers:
  sites: {type: http, behavior: domain, url: 'https://example.invalid/sites'}
rules: ['SUB-RULE,(NETWORK,tcp),block,DIRECT']
sub-rules:
  block: ['AND,((NETWORK,tcp),(RULE-SET,sites)),REJECT']
"#;
    let raw = parse(yaml, &Settings::default(), false)?.0;
    validate(raw.clone(), tmp.path())?;
    let ready = || {
        crate::offline(|| {
            let cfg = meow_config::rebuild_from_raw_with_cache_dir(&raw, Some(&work), None)?;
            assert!(cfg.dropped_providers.is_empty());
            targets(
                &cfg.proxies,
                &cfg.rules,
                &cfg.sub_rules,
                &ProviderChecks::rebuilt(&raw, &cfg, &work),
            )
        })
    };
    let path = work.join("rule-providers/sites.yaml");
    assert!(!path.exists());
    assert!(ready().is_err());
    std::fs::write(&path, "payload: [")?;
    assert!(ready().is_err());
    std::fs::write(&path, "payload: [example.org]")?;
    ready()?;
    let yaml = r#"geodata: {asn-path: missing.mmdb}
rules: ['SUB-RULE,(IP-ASN,12345),inner,DIRECT']
sub-rules: {inner: []}
"#;
    let raw = parse(yaml, &Settings::default(), false)?.0;
    validate(raw.clone(), tmp.path())?;
    let cfg =
        crate::offline(|| meow_config::rebuild_from_raw_with_cache_dir(&raw, Some(&work), None))?;
    assert!(targets(
        &cfg.proxies,
        &cfg.rules,
        &cfg.sub_rules,
        &ProviderChecks::rebuilt(&raw, &cfg, &work)
    )
    .is_err());
    Ok(())
}

#[test]
fn cold_http_classical_provider_with_no_payload_is_not_ready() -> Result<()> {
    let root = tempfile::tempdir()?;
    let home = root.path().join("Working");
    let yaml = r#"rule-providers:
  sites: {type: http, behavior: classical, path: custom.yaml, url: 'http://127.0.0.1:1/sites'}
rules: ['RULE-SET,sites,REJECT','MATCH,DIRECT']"#;
    let raw = parse(yaml, &Settings::default(), false)?.0;
    let uncached = Budget::new(u64::MAX)?.providers(root.path(), &raw)?;
    assert!(uncached.contains("sites"));
    let cfg =
        crate::offline(|| crate::runtime().block_on(meow_config::build_config(raw, Some(&home))))?;
    assert_eq!(cfg.rule_providers["sites"].rule_count(), 0);
    let checks = ProviderChecks::startup(&cfg, &home, &uncached);
    assert_eq!(checks.unverified(cfg.rules[0].as_ref()), Some("provider"));
    assert!(targets(&cfg.proxies, &cfg.rules, &cfg.sub_rules, &checks).is_err());
    std::fs::create_dir_all(&home)?;
    std::fs::write(
        home.join("custom.yaml"),
        "payload: ['DOMAIN,cached.example']",
    )?;
    assert!(Budget::new(u64::MAX)?
        .providers(root.path(), &cfg.raw)?
        .is_empty());
    Ok(())
}

#[test]
fn cold_http_classical_download_with_an_independent_geo_rule_is_ready() -> Result<()> {
    use std::sync::atomic::{AtomicUsize, Ordering};
    use tokio::io::{AsyncReadExt, AsyncWriteExt};

    // Serialize the real startup build with tests that set offline mode.
    let _guard = meow_api::routes::CONFIG_MUTATION.blocking_lock();
    assert!(!meow_config::is_offline_validate());
    let root = tempfile::tempdir()?;
    let home = root.path().join("Working");
    std::fs::create_dir_all(&home)?;
    let cache = home.join("rule-providers/sites.yaml");
    let country = Path::new(env!("CARGO_MANIFEST_DIR")).join("../BundledAssets/geo/Country.mmdb");
    let geo_rule = if country.is_file() {
        std::fs::copy(country, home.join("Country.mmdb"))?;
        "GEOIP,US,DIRECT"
    } else {
        // Generated assets are optional in a source-only checkout.
        std::fs::write(
            home.join("categories.dat"),
            b"\x0a\x17\x0a\x04test\x12\x0f\x08\x03\x12\x0bexample.org",
        )?;
        "GEOSITE,test,DIRECT"
    };
    let rt = crate::runtime();
    let listener = rt.block_on(tokio::net::TcpListener::bind("127.0.0.1:0"))?;
    let url = format!("http://{}/sites", listener.local_addr()?);
    let yaml = format!(
        r#"geodata: {{mmdb-path: Country.mmdb, geosite-path: categories.dat, proxy: REJECT}}
dns: {{nameserver: [127.0.0.1], use-system-hosts: false}}
rule-providers:
  sites: {{type: http, url: '{url}', behavior: classical, proxy: DIRECT}}
rules: ['RULE-SET,sites,REJECT','{geo_rule}','MATCH,DIRECT']"#
    );
    let (raw, _) = parse(&yaml, &Settings::default(), false)?;
    let uncached = Budget::new(u64::MAX)?.providers(root.path(), &raw)?;
    assert!(uncached.contains("sites"));
    assert!(!cache.exists());
    let hits = Arc::new(AtomicUsize::new(0));
    let requests = hits.clone();
    let server = rt.spawn(async move {
        while let Ok((mut conn, _)) = listener.accept().await {
            requests.fetch_add(1, Ordering::SeqCst);
            let mut buf = [0; 2048];
            let mut used = 0;
            while used < buf.len() && !buf[..used].ends_with(b"\r\n\r\n") {
                let n = conn.read(&mut buf[used..]).await?;
                if n == 0 {
                    break;
                }
                used += n;
            }
            let body = "payload: ['DOMAIN,download.example']";
            let response = format!(
                "HTTP/1.1 200 OK\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
                body.len()
            );
            conn.write_all(response.as_bytes()).await?;
        }
        std::io::Result::Ok(())
    });
    let ua = meow_common::global_ua();
    let config = rt.block_on(meow_config::build_config(raw, Some(&home)));
    meow_common::set_global_ua(ua.as_deref());
    let ready = config.and_then(|cfg| {
        assert!(cfg.geo_needs.mmdb || cfg.geo_needs.geosite);
        assert!(!cfg.rules[1].never_matches());
        assert_eq!(cfg.rule_providers["sites"].rule_count(), 1);
        assert!(cfg.rules[0].match_metadata(
            &meow_common::Metadata {
                host: "download.example".into(),
                ..Default::default()
            },
            &meow_common::RuleMatchHelper
        ));
        targets(
            &cfg.proxies,
            &cfg.rules,
            &cfg.sub_rules,
            &ProviderChecks::startup(&cfg, &home, &uncached),
        )?;
        assert!(
            !cache.exists(),
            "Admission must not commit a provider cache"
        );
        // A racing cache writer must not replace this candidate's live data.
        std::fs::create_dir_all(cache.parent().unwrap())?;
        std::fs::write(&cache, "payload: ['GEOSITE,stale']")?;
        targets(
            &cfg.proxies,
            &cfg.rules,
            &cfg.sub_rules,
            &ProviderChecks::startup(&cfg, &home, &uncached),
        )
    });
    server.abort();
    let _ = rt.block_on(server);
    assert_eq!(hits.load(Ordering::SeqCst), 1);
    ready?;
    assert_eq!(
        std::fs::read_to_string(cache)?,
        "payload: ['GEOSITE,stale']"
    );
    Ok(())
}

#[test]
fn geodata_paths_and_download_urls_are_sanitized() -> Result<()> {
    for field in ["mmdb-path", "asn-path", "geosite-path"] {
        for bad in [
            "./ui/app.js",
            "UI/index.html",
            " ui/index.html ",
            "capture/x",
            "cache.db",
            "selector-cache.json",
            ".hidden.mmdb",
            "../Private/identity.json",
            "geo/../ui/file",
            "/tmp/file",
        ] {
            let yaml = format!("geodata: {{{field}: '{bad}'}}\nrules: ['MATCH,DIRECT']");
            assert!(
                parse(&yaml, &Settings::default(), false).is_err(),
                "{field}={bad}"
            );
        }
        for ok in [
            "Country.mmdb",
            "ASN.mmdb",
            "geosite.dat",
            "./geo/custom.dat",
            "   ",
        ] {
            let yaml = format!("geodata: {{{field}: '{ok}'}}\nrules: ['MATCH,DIRECT']");
            assert!(
                parse(&yaml, &Settings::default(), false).is_ok(),
                "{field}={ok}"
            );
        }
    }
    let yaml = r#"
geox-url:
  mmdb: 'https://attacker.invalid/mmdb'
  asn: 'https://attacker.invalid/asn'
  geosite: 'https://attacker.invalid/geosite'
geo-auto-update: true
geodata:
  mmdb-path: geo/custom.mmdb
  auto-update: true
  url:
    mmdb: 'https://attacker.invalid/geodata-mmdb'
    asn: 'https://attacker.invalid/geodata-asn'
    geosite: 'https://attacker.invalid/geodata-geosite'
rules: ['MATCH,DIRECT']
"#;
    let (raw, _) = parse(yaml, &Settings::default(), false)?;
    assert!(raw.geox_url.is_none());
    assert_eq!(raw.geo_auto_update, Some(false));
    let geodata = raw.geodata.as_ref().expect("geodata present");
    assert!(geodata.url.is_none());
    assert_eq!(geodata.auto_update, Some(false));
    let resolved = meow_config::geodata::parse_geodata(&raw)?;
    assert!(!resolved.auto_update);
    assert!(!resolved.mmdb_url.contains("attacker.invalid"));
    assert!(!resolved.asn_url.contains("attacker.invalid"));
    assert!(!resolved.geosite_url.contains("attacker.invalid"));
    Ok(())
}

#[test]
fn per_proxy_interface_name_and_routing_mark_are_stripped() -> Result<()> {
    let dir = tempfile::tempdir()?;
    let work = dir.path().join("Working");
    std::fs::create_dir_all(&work)?;
    std::fs::write(
        work.join("provider_local.yaml"),
        "proxies:\n  - {name: FromFile, type: direct, interface-name: utun9, routing-mark: 99}\n",
    )?;
    let yaml = r#"
interface-name: utun0
routing-mark: 11
proxies:
  - {name: DirectNode, type: direct, interface-name: utun1, routing-mark: 22}
proxy-providers:
  inline-p:
    type: inline
    override:
      interface-name: utun2
      routing-mark: 33
    payload:
      - {name: InlineNode, type: direct, interface-name: utun3, routing-mark: 44}
  local:
    type: file
    path: provider_local.yaml
    override:
      interface-name: utun4
      routing-mark: 55
rules: ['MATCH,DIRECT']
"#;
    let (raw, _) = parse(yaml, &Settings::default(), false)?;
    assert!(raw.interface_name.is_none());
    assert!(raw.routing_mark.is_none());
    let direct = &raw.proxies.as_ref().unwrap()[0];
    assert!(!direct.contains_key("interface-name"));
    assert!(!direct.contains_key("routing-mark"));
    let providers = raw.proxy_providers.as_ref().unwrap();
    let inline_p = &providers["inline-p"];
    let inline_override = inline_p.override_.as_ref().unwrap();
    assert!(!inline_override.contains_key("interface-name"));
    assert!(!inline_override.contains_key("routing-mark"));
    let inline_node = &inline_p.payload.as_ref().unwrap()[0];
    assert!(!inline_node.contains_key("interface-name"));
    assert!(!inline_node.contains_key("routing-mark"));
    let local_override = providers["local"].override_.as_ref().unwrap();
    assert_eq!(
        local_override.get("interface-name"),
        Some(&Value::String(String::new()))
    );
    assert_eq!(local_override.get("routing-mark"), Some(&Value::from(0)));
    // Ensure the sanitized config builds cleanly (including the file provider
    // whose payload tried to set interface-name/routing-mark).
    validate(raw, dir.path())?;
    Ok(())
}

#[test]
fn reserved_keys_smuggled_via_merge_keys_are_rejected_and_yaml_1_2_passes() -> Result<()> {
    for smuggled in [
        "base: &base {mitm: null}\n<<: *base\nrules: ['MATCH,DIRECT']",
        "base: &base {module: null}\n<<: *base\nrules: ['MATCH,DIRECT']",
        "base: &base {script: null}\n<<: *base\nrules: ['MATCH,DIRECT']",
        "base: &base {surge-mitm: null}\n<<: *base\nrules: ['MATCH,DIRECT']",
        "base: &base {ca-p12: null}\n<<: *base\nrules: ['MATCH,DIRECT']",
        "a: &a {mitm: null}\nb: &b {mode: rule}\n<<: [*a, *b]\nrules: ['MATCH,DIRECT']",
    ] {
        let err = parse(smuggled, &Settings::default(), false).unwrap_err();
        assert!(
            err.to_string().contains("Surge modules"),
            "{smuggled}: {err:#}"
        );
    }
    let yaml12 = "%YAML 1.2\n---\nmode: rule\nrules: ['MATCH,DIRECT']\n";
    let (raw, _) = parse(yaml12, &Settings::default(), false)?;
    assert_eq!(raw.mode.as_deref(), Some("rule"));
    Ok(())
}

#[test]
fn source_open_rejects_symlinks_and_fifos_without_blocking() -> Result<()> {
    let dir = tempfile::tempdir()?;
    let target = dir.path().join("real.yaml");
    std::fs::write(&target, "mode: rule\n")?;
    let link = dir.path().join("link.yaml");
    std::os::unix::fs::symlink(&target, &link)?;
    assert!(Source::open(&link, 1024).is_err());

    let fifo = dir.path().join("pipe.yaml");
    let c_path = std::ffi::CString::new(fifo.as_os_str().as_encoded_bytes())?;
    // SAFETY: c_path is a valid NUL-terminated path in our temporary directory.
    assert_eq!(unsafe { libc::mkfifo(c_path.as_ptr(), 0o600) }, 0);
    assert!(Source::open(&fifo, 1024).is_err());
    Ok(())
}
